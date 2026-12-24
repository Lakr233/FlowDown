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
            case .activityReporting: "running"
            }
        }.filter { $0 != "date" }
    }

    // MARK: Place

    @Test
    func `the cards show below the answer of their turn, through every step of it, and pictures a tool read stay above`() async throws {
        try await withTemporarySession { session in
            session.addUser("A page.")
            let picture = session.addTool("flowdown_script")
            session.addAttachments([Item(type: .image, name: "photo", previewImage: Data([1]), imageRepresentation: Data([1]))], to: picture)
            let first = session.addTool("flowdown_script")
            session.addAttachments([Self.file("page.html"), Self.file("page.css")], to: first)
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == ["user A page.", "activity", "files photo", "files page.html,page.css"])
            #expect(MessageListView.endsInRunningSummary(session.listEntries(isExecuting: true)), "one line says what it is at, not one below the cards too")

            session.addAssistant("One more.")
            #expect(Self.kinds(session.listEntries(isExecuting: true)) == ["user A page.", "activity", "files photo", "reply One more.", "files page.html,page.css"])
            #expect(!MessageListView.endsInRunningSummary(session.listEntries(isExecuting: true)))
            let ids = session.listEntries(isExecuting: true).map(\.id)
            #expect(Set(ids).count == ids.count)

            let second = session.addTool("flowdown_script")
            session.addAttachments([Self.file("notes.md")], to: second)
            session.addAssistant("Done.")
            let whole = ["user A page.", "activity", "files photo", "reply One more.", "activity", "reply Done.", "files page.html,page.css", "files notes.md"]
            #expect(Self.kinds(session.listEntries()) == whole, "\(Self.kinds(session.listEntries()))")

            // The next turn starts below them, and a hint a turn ends with stays last.
            session.addUser("Another.")
            session.addAttachments([Self.file("b.md")], to: session.addTool("flowdown_script"))
            session.addAssistant("Half")
            session.appendNewMessage(role: .hint).update(\.document, to: "Stopped.")
            let entries = Self.kinds(session.listEntries())
            #expect(entries == whole + ["user Another.", "activity", "reply Half", "files b.md", "hint Stopped."], "\(entries)")
        }
    }

    // MARK: Opening

    @Test
    func `a page opens as the page, its scripts run, and it can be shared, while other text opens as text under its name`() async throws {
        let html = "<p id='p'>still</p><script>document.getElementById('p').textContent = 'alive'</script>"
        for name in ["page.html", "Page.HTM"] {
            let holder = AttachmentsBar.textPreview(for: Self.file(name, html))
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
            let viewer = try #require(AttachmentsBar.textPreview(for: Self.file(name, "# Notes")) as? TextEditorController)
            #expect(viewer.rootController.title == name && viewer.rootController.text == "# Notes" && !viewer.rootController.textView.isEditable)
        }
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
    }

    @Test
    func `saving a card elsewhere keeps no copy in Exports`() throws {
        let exporter = try #require(MessageMenuExecutor.exporter(for: Self.file("page.html", "<p>")))
        #expect(!exporter.savesPublicCopy(mode: .file) && !exporter.savesPublicCopy(mode: .text))
        let file = try #require(MessageMenuExecutor.exportFile(for: Self.file("page.html", "<p>")))
        #expect(file.data == Data("<p>".utf8) && file.name == "page.html" && file.pathExtension == "html")
    }
}
