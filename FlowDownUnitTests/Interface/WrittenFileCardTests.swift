import AlertController
import Combine
@testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit
import WebKit

/// The cards of the files the model writes for the user: where they show, how they open, and their menu.
@Suite(.serialized, .globalAppState)
@MainActor
struct WrittenFileCardTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias Item = AttachmentsBar.Item

    static func file(_ name: String, _ text: String = "text") -> Item { Item(type: .text, name: name, textRepresentation: text, storageSuffix: "") }

    static func kinds(_ entries: [MessageListView.Entry]) -> [String] {
        entries.map { entry in
            switch entry {
            case let .userContent(_, message, _): "user \(message.content)"
            case let .aiContent(_, message, _): "reply \(message.content)"
            case let .toolAttachments(_, attachments): "files \(attachments.items.map(\.name).joined(separator: ","))"
            case .activity: "activity"
            case .error: "error"
            case let .hint(id, text): id.hasPrefix("message.") ? "hint \(text)" : "date"
            case .previousVersions: "versions"
            case .activityReporting: "running"
            }
        }.filter { $0 != "date" }
    }

    // MARK: Place

    @Test
    func `written file cards defer until the turn finishes while tool images stay above and completed turns stay visible`() async throws {
        try await withTemporarySession { session in
            session.addUser("A page.")
            let picture = session.addTool("flowdown_script")
            session.addAttachments([Item(type: .image, name: "photo", previewImage: Data([1]), imageRepresentation: Data([1]))], to: picture)
            let first = session.addTool("flowdown_script")
            session.addAttachments([Self.file("page.html"), Self.file("page.css")], to: first)
            // While executing, written document cards stay deferred; tool images stay right below the activity block.
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == ["user A page.", "activity", "files photo"])
            #expect(MessageListView.endsInRunningSummary(session.listEntries(isExecuting: true)), "tool images follow the running summary, not an extra blank loader")

            session.addAssistant("One more.")
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == ["user A page.", "activity", "files photo", "reply One more."])
            #expect(!MessageListView.endsInRunningSummary(session.listEntries(isExecuting: true)))
            let ids = session.listEntries(isExecuting: true).map(\.id)
            #expect(Set(ids).count == ids.count)

            let second = session.addTool("flowdown_script")
            session.addAttachments([Self.file("notes.md")], to: second)
            session.addAssistant("Done.")
            // Still executing: written document cards remain hidden until execution ends.
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == ["user A page.", "activity", "files photo", "reply One more.", "activity", "reply Done."])

            // Turn finished (`isExecuting: false`): written document cards appear once below the final reply.
            let whole = ["user A page.", "activity", "files photo", "reply One more.", "activity", "reply Done.", "files page.html,page.css", "files notes.md"]
            #expect(Self.kinds(session.listEntries()) == whole, "\(Self.kinds(session.listEntries()))")

            // Turn 2 starts executing: Turn 1's completed written-file cards remain visible, while Turn 2's card stays hidden.
            session.addUser("Another.")
            session.addAttachments([Self.file("b.md")], to: session.addTool("flowdown_script"))
            session.addAssistant("Half")
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == whole + ["user Another.", "activity", "reply Half"])

            // Turn 2 stops with a hint (`isExecuting: false`): Turn 2's written file appears before the trailing turn hint.
            session.appendNewMessage(role: .hint).update(\.document, to: "Stopped.")
            let stoppedEntries = Self.kinds(session.listEntries())
            #expect(stoppedEntries == whole + ["user Another.", "activity", "reply Half", "files b.md", "hint Stopped."], "\(stoppedEntries)")

            // Turn 3 ends with an error (`isExecuting: false`): Turn 3's written file still appears once the turn finishes.
            session.addUser("Third.")
            session.addAttachments([Self.file("c.md")], to: session.addTool("flowdown_script"))
            session.addAssistant(ReplyErrorDocument.document(for: "Network failed."))
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == stoppedEntries + ["user Third.", "activity", "error"])
            let erroredEntries = Self.kinds(session.listEntries())
            #expect(erroredEntries == stoppedEntries + ["user Third.", "activity", "error", "files c.md"], "\(erroredEntries)")
        }
    }

    @Test
    func `sending Turn 2 keeps Turn 1 completed written file cards visible during the async pre-write executing window`() async throws {
        // Part 1: Direct transient-window check right after `notePreExecutionMessages` + `isExecuting = true`
        // before Turn 2's user message has been appended.
        try await withTemporarySession { session in
            session.addUser("Build summary.")
            let firstTool = session.addTool("flowdown_script")
            session.addAttachments([Self.file("summary.md")], to: firstTool)
            session.addAssistant("Here is summary.md.")

            let completedTurn1 = ["user Build summary.", "activity", "reply Here is summary.md.", "files summary.md"]
            #expect(Self.kinds(session.listEntries(isExecuting: false)) == completedTurn1)

            // Simulate Turn 2 send starting: `notePreExecutionMessages()` runs before `markSessionExecuting`.
            // While `writeUserMessage` is still async-writing Turn 2's user message, `isExecuting` is true
            // while `messages` still ends on Turn 1's completed reply.
            session.notePreExecutionMessages()
            let preWriteEntries = session.listEntries(isExecuting: true)
            #expect(Self.kinds(preWriteEntries) == completedTurn1, "Turn 1 written-file card must not flash away before Turn 2 user message lands: \(Self.kinds(preWriteEntries))")
            #expect(preWriteEntries.compactMap(\.aiReply).last?.isStreaming == false, "Turn 1 completed reply must not flip to isStreaming")

            // Once Turn 2 writes its user message and creates a new written file, Turn 1's card stays visible
            // while Turn 2's new written-file card remains deferred until Turn 2 completes.
            session.addUser("Follow-up.")
            let secondTool = session.addTool("flowdown_script")
            session.addAttachments([Self.file("report.md")], to: secondTool)
            session.addAssistant("Working on report.")
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == completedTurn1 + ["user Follow-up.", "activity", "reply Working on report."])

            // Turn 2 finishes: `clearPreExecutionMessages()` + `isExecuting = false` reveals Turn 2's card.
            session.clearPreExecutionMessages()
            #expect(Self.kinds(session.listEntries(isExecuting: false)) == completedTurn1 + ["user Follow-up.", "activity", "reply Working on report.", "files report.md"])
        }

        // Part 2: End-to-end `FDConvSession` check observing every messages/execution update across Turn 2 send.
        typealias W = FDConvWrittenFileTests
        typealias Script = FDConvSessionTests.Script
        let script = try Script([
            .stream(W.running(W.adding("summary.md", "# Summary"))),
            .stream(Script.text("Turn 1 done.")),
            .held([Script.chunk(["role": "assistant", "content": "Turn 2 streaming"])], then: [Script.chunk([:], finish: "stop"), Script.done]),
        ])
        try await FDConvSessionTests.run(tools: [W.tool], script: script) { h in
            try await h.sendAndWait("Write summary.", tools: true)
            let listView = MessageListView()
            listView.session = h.session

            let beforeTurn2 = Self.kinds(listView.entries(from: h.session.messages, isExecuting: false))
            #expect(beforeTurn2.contains("files summary.md"), "\(beforeTurn2)")

            var observedKinds: [[String]] = []
            let cancellable = h.session.messagesDidChange.sink { messages, _ in
                let executing = ConversationSessionManager.shared.isSessionExecuting(h.session.id)
                observedKinds.append(Self.kinds(listView.entries(from: messages, isExecuting: executing)))
            }
            let execCancellable = ConversationSessionManager.shared.executingSessionsPublisher
                .map { $0.contains(h.session.id) }
                .removeDuplicates()
                .sink { executing in
                    observedKinds.append(Self.kinds(listView.entries(from: h.session.messages, isExecuting: executing)))
                }
            defer {
                cancellable.cancel()
                execCancellable.cancel()
            }

            let finished = h.send("Second turn.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) {
                h.session.messages.contains { $0.role == .assistant && $0.document.contains("Turn 2 streaming") }
            }
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await h.settle()

            #expect(!observedKinds.isEmpty)
            for snapshot in observedKinds {
                #expect(snapshot.contains("files summary.md"), "summary.md flashed hidden in snapshot: \(snapshot)")
            }
        }
    }

    // MARK: Opening

    @Test
    func `a page opens as the page, its scripts run, and it can be shared, while other text opens as text under its name`() async throws {
        let html = "<p id='p'>still</p><script>document.getElementById('p').textContent = 'alive'</script>"
        for name in ["page.html", "Page.HTM"] {
            let holder = AttachmentsBar.textPreview(for: Self.file(name, html), runsPage: true)
            let preview = try #require(Self.descendant(of: holder, HTMLPreviewController.self))
            #expect(preview.title == name)
            preview.loadViewIfNeeded()
            #expect(preview.navigationItem.leftBarButtonItem?.title == String(localized: "Share"))
            let webView = try #require(preview.webView)
            try withWindow(root: holder) { window, _ in
                window.layoutIfNeeded()
                let bar = try #require(preview.navigationController?.navigationBar)
                #expect(bar.bounds.height > 0 && webView.convert(webView.bounds, to: nil).minY >= bar.convert(bar.bounds, to: nil).maxY, "the bar is clear: its title could not be read over the page")
            }
            var shown = ""
            try await ConvTest.waitUntil(timeout: .seconds(30)) {
                webView.evaluateJavaScript("document.getElementById('p').textContent") { value, _ in shown = value as? String ?? "" }
                return shown == "alive"
            }
        }
        // A code block's preview has no file to share.
        let code = HTMLPreviewController(content: html)
        code.loadViewIfNeeded()
        #expect(code.navigationItem.leftBarButtonItem == nil && code.title == String(localized: "Preview"))

        for name in ["notes.md", "html", "page.html.txt"] {
            let viewer = try #require(AttachmentsBar.textPreview(for: Self.file(name, "# Notes"), runsPage: true) as? TextEditorController)
            #expect(viewer.rootController.title == name && viewer.rootController.text == "# Notes" && !viewer.rootController.textView.isEditable)
        }
    }

    @Test
    func `a tap runs a page the model wrote, and shows one the user attached as text`() async throws {
        let page = Self.file("page.html", "<p>page</p>")
        let written = ToolAttachmentsView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        written.show(.init(items: [page]), for: "written")
        let attached = UserMessageView(frame: written.frame)
        try await withTemporarySession { attached.show(.init(from: $0.addUser("Look.")), attachments: .init(items: [page])) }
        for (row, runs) in [(written as UIView, true), (attached, false)] {
            try await withAsyncWindow { _, controller in
                controller.view.addSubview(row)
                row.layoutIfNeeded()
                let bar = try #require(Self.subview(of: row, AttachmentsBar.self) { !$0.isHidden })
                bar.presentPreview(for: page)
                let shown = try #require(controller.presentedViewController)
                #expect((Self.descendant(of: shown, HTMLPreviewController.self) != nil) == runs)
                #expect((shown as? TextEditorController)?.rootController.text == (runs ? nil : "<p>page</p>"))
                controller.dismiss(animated: false)
            }
        }
    }

    /// Games keep their score there, and stop at an error without it.
    @Test
    func `a page can keep things while it is open, and nothing after`() async throws {
        let html = "<p id='p'></p><script>let n; try { n = Number(localStorage.getItem('n')) + 1; localStorage.setItem('n', n) } catch (e) { n = e.name }"
            + "; document.getElementById('p').textContent = n + ' ' + isSecureContext</script>"
        for _ in 0 ..< 2 {
            let preview = HTMLPreviewController(content: html)
            preview.loadViewIfNeeded()
            let webView = try #require(preview.webView)
            var shown = ""
            try await ConvTest.waitUntil(timeout: .seconds(30)) {
                webView.evaluateJavaScript("document.getElementById('p').textContent") { value, _ in shown = value as? String ?? "" }
                return !shown.isEmpty
            }
            #expect(shown == "1 false")
        }
    }

    /// Counts its starts, as a game would its rounds, and says so.
    private static let game = """
    <p id='p'></p><a id='part' href='#part'>part</a><a id='site' href='https://example.com/'>site</a><a id='blank' href='https://example.com/' target='_blank'>new window</a>
    <a id='mail' href='mailto:a@example.com'>mail</a><a id='other' href='more.html'>other page</a><form id='form'><input name='q'></form>
    <script>localStorage.n = Number(localStorage.n || 0) + 1; document.getElementById('p').textContent = 'start ' + localStorage.n</script>
    """

    /// What the page shows, or "blank" when the game is not on it, once it is `expected` or three seconds have passed.
    private static func shown(in webView: WKWebView, after script: String = "", waitingFor expected: String) async throws -> String {
        _ = try? await webView.evaluateJavaScript(script + "; 1")
        var shown = ""
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            shown = await (try? webView.evaluateJavaScript("document.getElementById('p') ? document.getElementById('p').textContent + location.search + location.hash : 'blank'")) as? String ?? "blank"
        } while shown != expected && ContinuousClock.now < deadline
        return shown
    }

    @Test
    func `playing again starts the page again, from a file and from a code block, and a link in the page stays in it`() async throws {
        for preview in [HTMLPreviewController(content: Self.game), HTMLPreviewController(content: Self.game, file: (Data(Self.game.utf8), "game", "html"))] {
            preview.loadViewIfNeeded()
            let webView = try #require(preview.webView)
            #expect(try await Self.shown(in: webView, waitingFor: "start 1") == "start 1")
            let over = "document.getElementById('p').textContent = 'over'"
            #expect(try await Self.shown(in: webView, after: "\(over); location.reload()", waitingFor: "start 2") == "start 2")
            #expect(try await Self.shown(in: webView, after: "\(over); location.href = location.href", waitingFor: "start 3") == "start 3")
            // Keeps what was asked for, or a page that adds it at the start would do so for ever.
            #expect(try await Self.shown(in: webView, after: "\(over); document.getElementById('form').submit()", waitingFor: "start 4?q=") == "start 4?q=")
            // Another part of the page: the same page, still running.
            #expect(try await Self.shown(in: webView, after: "\(over); document.getElementById('part').click()", waitingFor: "over?q=#part") == "over?q=#part")
            #expect(try await Self.shown(in: webView, after: "location.reload()", waitingFor: "start 5?q=") == "start 5?q=")
            // A page that is not in the file.
            #expect(try await Self.shown(in: webView, after: "\(over); document.getElementById('other').click()", waitingFor: "-") == "over?q=")
        }
    }

    @Test
    func `a link to a website asks before it opens the browser, and the page stays`() async throws {
        for script in ["document.getElementById('site').click()", "location.href = 'https://example.com/'", "document.getElementById('blank').click()"] {
            let preview = HTMLPreviewController(content: Self.game)
            try await withAsyncWindow(root: preview) { window, _ in
                // In a window that is not drawn, an alert is taken down again as soon as it is presented.
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                let webView = try #require(preview.webView)
                #expect(try await Self.shown(in: webView, waitingFor: "start 1") == "start 1")
                #expect(try await Self.shown(in: webView, after: script, waitingFor: "-") == "start 1", "\(script)")
                #expect(preview.presentedViewController is AlertViewController, "\(script)")
                preview.dismiss(animated: false)
            }
        }
        // Anything else, such as another app's link, opens nothing.
        let preview = HTMLPreviewController(content: Self.game)
        try await withAsyncWindow(root: preview) { window, _ in
            window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
            let webView = try #require(preview.webView)
            #expect(try await Self.shown(in: webView, waitingFor: "start 1") == "start 1")
            #expect(try await Self.shown(in: webView, after: "document.getElementById('mail').click()", waitingFor: "-") == "start 1")
            #expect(preview.presentedViewController == nil)
        }
    }

    /// Presses a button of the alert over `controller` once it is there; Escape without a title.
    private static func press(_ title: String.LocalizationValue?, over controller: UIViewController) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(10)) {
            controller.presentedViewController.map { !$0.isBeingPresented && !$0.isBeingDismissed } ?? false
        }
        let alert = try #require(controller.presentedViewController as? AlertViewController)
        guard let title = title.map({ String(localized: $0) }) else { return alert.escapePressed() }
        let button = try #require(subview(of: alert.view, UIView.self) { $0.accessibilityLabel == title && $0.accessibilityTraits.contains(.button) })
        _ = button.accessibilityActivate()
        try await ConvTest.waitUntil(timeout: .seconds(10)) { controller.presentedViewController !== alert }
    }

    /// Games ask at the start, before the page is on screen.
    @Test
    func `a page can say something, ask for a text and ask for a yes or no`() async throws {
        let html = "<p id='p'></p><script>alert('Ready?'); const name = prompt('Name?', 'Ann'); const sure = confirm('Sure?')"
            + "; document.getElementById('p').textContent = name + ' ' + sure</script>"
        let answers: [([String.LocalizationValue?], String)] = [(["OK", "OK", "OK"], "Ann true"), (["OK", "Cancel", "Cancel"], "null false"), ([nil, "OK", nil], "Ann false")]
        for (buttons, expected) in answers {
            let preview = HTMLPreviewController(content: html)
            try await withAsyncWindow(root: preview) { window, _ in
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                for button in buttons { try await Self.press(button, over: preview) }
                #expect(try await Self.shown(in: #require(preview.webView), waitingFor: expected) == expected)
            }
        }
    }

    @Test
    func `a dialog of a page goes with it, and none shows once it is closed`() async throws {
        try await withAsyncWindow { window, controller in
            window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
            let preview = HTMLPreviewController(content: "<p id='p'>page</p>")
            controller.present(preview, animated: false)
            let webView = try #require(preview.webView)
            #expect(try await Self.shown(in: webView, waitingFor: "page") == "page")
            let ask = "setTimeout(() => { const p = document.getElementById('p'); p.textContent = 'asked'; p.textContent = 'answered ' + confirm('Sure?') })"
            _ = try await webView.evaluateJavaScript(ask)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { preview.presentedViewController is AlertViewController }
            controller.dismiss(animated: false)
            #expect(try await Self.shown(in: webView, waitingFor: "answered false") == "answered false")
            try await ConvTest.waitUntil(timeout: .seconds(10)) { controller.presentedViewController == nil }

            // The page still runs and asks again: nothing shows, and it hears back.
            _ = try await webView.evaluateJavaScript("document.getElementById('p').textContent = 'page'; \(ask)")
            #expect(try await Self.shown(in: webView, waitingFor: "answered false") == "answered false")
            #expect(controller.presentedViewController == nil && preview.presentedViewController == nil)
        }
    }

    /// Such as a prompt that wants a name until it gets one: Cancel only asks again, and the dialogs cover Done.
    @Test(arguments: ["alert", "prompt"], [true, false])
    func `a page that asks again and again can be closed, or goes on`(_ call: String, closes: Bool) async throws {
        try await withAsyncWindow { window, controller in
            window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
            let preview = HTMLPreviewController(content: "<p id='p'>page</p>")
            controller.present(preview, animated: false)
            let webView = try #require(preview.webView)
            #expect(try await Self.shown(in: webView, waitingFor: "page") == "page")
            _ = try await webView.evaluateJavaScript("setTimeout(() => { for (let n = 1; n < 9; n++) \(call)('Again ' + n); document.title = 'heard' })")
            let answer: String.LocalizationValue = call == "alert" ? "OK" : "Cancel"
            for _ in 1 ... 5 { try await Self.press(answer, over: preview) }
            try await Self.press(closes ? "Close" : "Continue", over: preview)
            if closes {
                try await ConvTest.waitUntil(timeout: .seconds(10)) { controller.presentedViewController == nil }
            } else {
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    preview.presentedViewController.map { Self.subview(of: $0.view, UILabel.self) { $0.text == "Again 6" } != nil } ?? false
                }
                for _ in 6 ... 8 { try await Self.press(answer, over: preview) }
                #expect(controller.presentedViewController === preview)
            }
            try await ConvTest.waitUntil(timeout: .seconds(10)) { webView.title == "heard" }
        }
    }

    /// The title is read without waiting for the page, which stands still until it hears back.
    @Test(arguments: ["alert('Sure?')", "confirm('Sure?')", "prompt('Sure?')"])
    func `a page whose window is closed under its dialog hears back`(_ call: String) async throws {
        let preview = HTMLPreviewController(content: "<p id='p'>page</p>")
        try await withAsyncWindow(root: preview) { window, _ in
            let webView = try #require(preview.webView)
            window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
            #expect(try await Self.shown(in: webView, waitingFor: "page") == "page")
            _ = try await webView.evaluateJavaScript("setTimeout(() => { document.title = 'asked'; \(call); document.title = 'heard' })")
            try await ConvTest.waitUntil(timeout: .seconds(10)) { preview.presentedViewController is AlertViewController }
            // As the system does when the user closes the window.
            window.windowScene = nil
            NotificationCenter.default.post(name: UIScene.didDisconnectNotification, object: nil)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { webView.title == "heard" }
        }
    }

    // MARK: Previous Versions

    /// The files of a version that is not shown have no row in the chat: one that is not here yet is looked for in the records.
    @Test
    func `previous versions show the files each of them wrote, which open and are shared, and change nothing`() async throws {
        typealias W = FDConvWrittenFileTests
        typealias Script = FDConvSessionTests.Script
        let script = try Script([
            .stream(W.running(W.adding("page.html", "<p>old</p>") + W.adding("notes.md", "# Old"))), .stream(W.running("1 + 1", id: "call_2")), .stream(Script.text("Old.")),
            .stream(W.running(W.adding("page.html", "<p>new</p>"), id: "call_3")), .stream(Script.text("New.")),
            .stream(Script.text("No page.")),
        ])
        try await FDConvSessionTests.run(tools: [W.tool], script: script) { h in
            try await h.sendAndWait("A page.", tools: true)
            for _ in 0 ..< 2 { try await FDConvPromptCacheTests.retry(h, #require(h.session.messages.last { $0.role == .assistant })) }
            try await h.settle()
            // The old page is not here yet as the conversation is opened.
            let file = ConversationPackage.attachmentURL(package: h.store.packageURL, fileName: W.fileName("<p>old</p>"))
            let aside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: file, to: aside)
            await h.reopen()
            let (list, records) = (W.list(h), try Data(contentsOf: h.store.jsonlURL))
            #expect(list == ["user A page.", "reply No page."], "\(list)")

            try await withAsyncWindow { window, controller in
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                let listView = MessageListView()
                listView.frame = controller.view.bounds
                controller.view.addSubview(listView)
                listView.session = h.session
                try await ConvTest.waitUntil(timeout: .seconds(30)) {
                    listView.layoutIfNeeded()
                    return Self.subview(of: listView, AiMessageView.self) { $0.onOpenPreviousVersions != nil && $0.window != nil } != nil
                }
                try #require(Self.subview(of: listView, AiMessageView.self) { $0.onOpenPreviousVersions != nil }).onOpenPreviousVersions?()
                let versions = try #require(controller.presentedViewController.flatMap { Self.descendant(of: $0, PreviousVersionsController.self) })
                versions.loadViewIfNeeded()
                versions.view.layoutIfNeeded()
                @MainActor func bars() -> [AttachmentsBar] { Self.subviews(of: versions.view, AttachmentsBar.self).filter { !$0.isHidden } }
                @MainActor func cards() -> [[String]] { bars().map { $0.attachments.map { "\($0.value.name): \($0.value.textRepresentation)" } } }
                try? await ConvTest.waitUntil(timeout: .seconds(5)) { cards().first == ["page.html: <p>new</p>"] }
                #expect(cards() == [["page.html: <p>new</p>"], ["page.html: ", "notes.md: # Old"]], "\(cards())")

                let bar = try #require(bars().last)
                let page = try #require(bar.attachments.map(\.value).first)
                #expect(bar.isDeletable == false && bar.contextMenuConfigurationProvider?(page, IndexPath(item: 0, section: 0)) != nil)
                let actions = bar.accessibilityCustomActionsProvider?(page).map(\.name) ?? []
                #expect(actions.contains(String(localized: "Share")) && !actions.contains(String(localized: "Add to Input")), "\(actions)")

                // Here now: the tap opens it, running, over the versions.
                try FileManager.default.moveItem(at: aside, to: file)
                bar.presentPreview(for: page)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { versions.presentedViewController != nil }
                let preview = try #require(versions.presentedViewController.flatMap { Self.descendant(of: $0, HTMLPreviewController.self) })
                #expect(preview.title == "page.html")
                preview.loadViewIfNeeded()
                let webView = try #require(preview.webView)
                var text = ""
                try await ConvTest.waitUntil(timeout: .seconds(30)) {
                    webView.evaluateJavaScript("document.body.textContent") { value, _ in text = value as? String ?? "" }
                    return !text.isEmpty
                }
                #expect(text == "old")
                controller.dismiss(animated: false)
            }
            try await h.settle()
            #expect(try W.list(h) == list && Data(contentsOf: h.store.jsonlURL) == records)
        }
    }

    private static func subviews<T: UIView>(of view: UIView, _: T.Type) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { subviews(of: $0, T.self) }
    }

    private static func subview<T: UIView>(of view: UIView, _: T.Type, where matches: (T) -> Bool) -> T? {
        if let found = view as? T, matches(found) { return found }
        return view.subviews.compactMap { subview(of: $0, T.self, where: matches) }.first
    }

    private static func descendant<T: UIViewController>(of controller: UIViewController, _: T.Type) -> T? {
        if let found = controller as? T { return found }
        controller.loadViewIfNeeded()
        let below = controller.children + ((controller as? UINavigationController)?.viewControllers ?? [])
        return below.lazy.compactMap { descendant(of: $0, T.self) }.first
    }

    // MARK: Menu

    @Test
    func `the menu shares and adds to the input, and saves elsewhere where Share cannot`() {
        var ref = MenuAttachmentRef(id: UUID().uuidString, messageID: "m", conversationID: "c", kind: .file, fileName: "page.html")
        func outline() -> String {
            MenuPlanner.plan(subject: .messageAttachment(ref), place: MenuPlace(screen: .messageAttachmentTile), surface: .contextMenu, facts: MenuFacts()).outline
        }
        #expect(outline() == "\u{AB}page.html\u{BB} [Quick Look|Share|Add to Input]")
        ref.canExport = true
        #expect(outline() == "\u{AB}page.html\u{BB} [Quick Look|Share|Export Document|Add to Input]")
        ref.canAddToInput = false
        #expect(outline() == "\u{AB}page.html\u{BB} [Quick Look|Share|Export Document]")
    }

    @Test
    func `saving a card elsewhere keeps no copy in Exports`() throws {
        let exporter = try #require(MessageMenuExecutor.exporter(for: Self.file("page.html", "<p>")))
        #expect(!exporter.savesPublicCopy(mode: .file) && !exporter.savesPublicCopy(mode: .text))
        let file = try #require(MessageMenuExecutor.exportFile(for: Self.file("page.html", "<p>")))
        #expect(file.data == Data("<p>".utf8) && file.name == "page.html" && file.pathExtension == "html")
        #expect(MessageMenuExecutor.exportFile(for: Self.file("Makefile", "all:"))?.pathExtension == "", "not Makefile.txt")
        #expect(MessageMenuExecutor.exportFile(for: Item(type: .text, name: "A web page", textRepresentation: "text"))?.pathExtension == "txt")
    }
}
