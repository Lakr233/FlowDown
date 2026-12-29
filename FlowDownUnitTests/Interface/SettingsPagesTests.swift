import Combine
import ConfigurableKit
@testable import FlowDown
import Foundation
import MarkdownView
import RunestoneEditor
import Storage
import Testing
import UIKit

/// What the pages of Settings show after a search, after an editor and at their end.
@Suite(.serialized, .globalAppState)
@MainActor
struct SettingsPagesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    private static func views<V: UIView>(_: V.Type, in root: UIView) -> [V] {
        [root as? V].compactMap(\.self) + root.subviews.flatMap { views(V.self, in: $0) }
    }

    // MARK: Model list

    @Test
    func `cancelling the search of the model list brings the whole list back`() async throws {
        let names = ["search-first-\(UUID().uuidString)", "search-second-\(UUID().uuidString)"]
        let models = names.map { name in
            let profile = CloudModel(deviceId: Storage.deviceId)
            profile.update(\.model_identifier, to: name)
            return ModelManager.shared.newCloudModel(profile: profile)
        }
        defer { models.forEach { ModelManager.shared.removeCloudModel(identifier: $0.id) } }

        let page = SettingController.SettingContent.ModelController()
        let filter = (page.showCloudModels, page.showLocalModels)
        defer { (page.showCloudModels, page.showLocalModels) = filter }
        (page.showCloudModels, page.showLocalModels) = (true, true)
        let ids = Set(models.map(\.id))
        func shown() -> Set<String> { ids.intersection(page.dataSource.snapshot().itemIdentifiers.map(\.identifier)) }

        try await withAsyncWindow(root: UINavigationController(rootViewController: page), makeKey: true) { window, _ in
            window.layoutIfNeeded()
            // A change of the models refills the list as well, so the last one has to be through.
            var lastChange = ContinuousClock.now
            let changes = ModelManager.shared.cloudModels.sink { _ in lastChange = .now }
            defer { changes.cancel() }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { shown() == ids && lastChange.duration(to: .now) > .seconds(2) }
            let search = try #require(page.navigationItem.searchController)
            search.isActive = true
            try await ConvTest.waitUntil(timeout: .seconds(30)) { search.presentingViewController != nil && !search.isBeingPresented }
            search.searchBar.text = names[0]
            page.searchBar(search.searchBar, textDidChange: names[0])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { shown() == [models[0].id] }

            search.isActive = false
            try await ConvTest.waitUntil(timeout: .seconds(30)) { search.presentingViewController == nil }
            try? await ConvTest.waitUntil { shown() == ids }
            #expect(search.searchBar.text?.isEmpty != false)
            #expect(shown() == ids, "\(shown().count) of 2 models are back")
        }
    }

    @Test
    func `the model list finds a model by the name it shows, and says when nothing matches`() async throws {
        let (shownName, identifier) = ("Shown \(UUID().uuidString)", "vendor/hidden-\(UUID().uuidString)")
        let profile = CloudModel(deviceId: Storage.deviceId)
        profile.update(\.model_identifier, to: identifier)
        profile.update(\.name, to: shownName)
        let model = ModelManager.shared.newCloudModel(profile: profile)
        defer { ModelManager.shared.removeCloudModel(identifier: model.id) }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { ModelManager.shared.cloudModels.value.contains { $0.id == model.id } }

        let page = SettingController.SettingContent.ModelController()
        let filter = (page.showCloudModels, page.showLocalModels)
        defer { (page.showCloudModels, page.showLocalModels) = filter }
        (page.showCloudModels, page.showLocalModels) = (true, true)
        page.loadViewIfNeeded()
        let search = try #require(page.navigationItem.searchController)
        func isFound(by text: String) -> Bool {
            search.searchBar.text = text
            page.commitSearch()
            return page.dataSource.snapshot().itemIdentifiers.contains { $0.identifier == model.id }
        }
        #expect(isFound(by: identifier) && page.noMatchLabel.isHidden)
        #expect(isFound(by: shownName.lowercased()) && page.noMatchLabel.isHidden)
        #expect(!isFound(by: "nothing-\(UUID().uuidString)") && !page.noMatchLabel.isHidden)
        #expect(isFound(by: "") && page.noMatchLabel.isHidden)
    }

    // MARK: Languages

    private static func bundle(_ language: String) throws -> Bundle {
        try #require(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
    }

    @Test(arguments: [("en", ", "), ("fr", ", "), ("ja", "、"), ("zh-Hans", "，"), ("zh-Hant", "，")])
    func `the details of a row are separated with the comma of the language`(language: String, comma: String) throws {
        let text = try String(localized: ", ", bundle: Self.bundle(language))
        #expect(text == comma)
    }

    @Test(arguments: ["zh-Hant-TW", "zh-Hant-HK", "zh-TW"])
    func `the privacy policy is complete in Traditional Chinese`(preference: String) throws {
        func policy(for preference: String) throws -> [Substring] {
            let language = try #require(Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: [preference]).first)
            let url = Bundle.main.url(forResource: "PrivacyPolicy", withExtension: "md", subdirectory: nil, localization: language)
            return try String(contentsOf: #require(url), encoding: .utf8).split(separator: "\n")
        }
        let (traditional, simplified) = try (policy(for: preference), policy(for: "zh-Hans-CN"))
        #expect(traditional.first == "# 隱私權政策")
        #expect(traditional.count == simplified.count)
    }

    // MARK: MCP headers

    private static func headersRow(of page: MCPEditorController) throws -> ConfigurableInfoView {
        page.loadViewIfNeeded()
        let row = views(ConfigurableInfoView.self, in: page.view).first { $0.titleLabel.text == String(localized: "Headers") }
        return try #require(row)
    }

    /// Opens the headers of a server with a tap, changes them and taps Done.
    private static func editHeaders(of page: MCPEditorController, _ change: (JsonStringMapEditorController) async throws -> Void = { _ in }) async throws {
        let navigation = UINavigationController(rootViewController: page)
        try headersRow(of: page).valueLabel.sendActions(for: .touchUpInside)
        let editor = try #require(navigation.topViewController as? JsonStringMapEditorController)
        editor.loadViewIfNeeded()
        // The colors of the text arrive later and are no change.
        try await Task.sleep(for: .milliseconds(500))
        try await change(editor)
        editor.done()
        page.refreshUI()
    }

    /// Runs `body` with a server whose headers are in a Keychain of its own.
    private static func withServer(header: String, _ body: (ModelContextServer.ID, FakeKeychainBackend) async throws -> Void) async throws {
        let previous = MCPService.shared.secretStore
        let keychain = FakeKeychainBackend()
        MCPService.shared.secretStore = SecretStore(backend: keychain)
        let server = MCPService.shared.create {
            $0.update(\.endpoint, to: "https://mcp.example.com/mcp/")
            $0.update(\.header, to: header)
        }
        defer {
            MCPService.shared.remove(server.id)
            MCPService.shared.secretStore = previous
        }
        try await body(server.id, keychain)
    }

    @Test(arguments: [nil, #"{"X-Test": "1"}"#])
    func `the headers of an MCP server are set only when there is one`(typed: String?) async throws {
        try await Self.withServer(header: "") { id, _ in
            let page = MCPEditorController(clientId: id)
            try await Self.editHeaders(of: page) { if let typed { $0.textView.text = typed } }
            let headers = MCPService.shared.server(with: id)?.header
            #expect(typed == nil ? headers == "" : headers?.contains("X-Test") == true)
            let value = try Self.headersRow(of: page).value
            #expect(value == (typed == nil ? String(localized: "No Headers") : String(localized: "Configured")))
        }
    }

    @Test
    func `headers that are not on this device yet stay expected when their editor is closed unchanged`() async throws {
        try await Self.withServer(header: #"{"X-Test": "1"}"#) { id, _ in
            let arriving = FakeKeychainBackend()
            MCPService.shared.secretStore = SecretStore(backend: arriving)
            let page = MCPEditorController(clientId: id)
            let missing = String(localized: "Headers are not on this device yet.")
            let before = try Self.headersRow(of: page).value
            #expect(before == missing)

            try await Self.editHeaders(of: page)
            let after = try Self.headersRow(of: page).value
            #expect(after == missing)
            #expect(arriving.writeCount == 0 && arriving.deleteCount == 0)
        }
    }

    @Test
    func `headers that are not on this device yet are given up by typing and emptying the editor`() async throws {
        try await Self.withServer(header: #"{"X-Test": "1"}"#) { id, _ in
            MCPService.shared.secretStore = SecretStore(backend: FakeKeychainBackend())
            let page = MCPEditorController(clientId: id)
            try await Self.editHeaders(of: page) { editor in
                editor.textView.insertText("x")
                editor.textView.text = ""
            }
            let value = try Self.headersRow(of: page).value
            #expect(value == String(localized: "No Headers"))
        }
    }

    @Test(arguments: [#"{"X-Test": "1"}"#, "{\n\n}"])
    func `emptied headers and an empty object of an older version are stored as no headers`(stored: String) async throws {
        try await Self.withServer(header: stored) { id, _ in
            let page = MCPEditorController(clientId: id)
            let before = try Self.headersRow(of: page).value
            #expect(before == String(localized: "Configured"))
            try await Self.editHeaders(of: page) { if stored.contains("X-Test") { $0.textView.text = "" } }
            let (headers, value) = try (MCPService.shared.server(with: id)?.header, Self.headersRow(of: page).value)
            #expect(headers == "" && value == String(localized: "No Headers"))
        }
    }

    @Test
    func `closing the headers of an MCP server twice stores them once`() async throws {
        try await Self.withServer(header: #"{"X-B": "2", "X-A": "1"}"#) { id, keychain in
            let page = MCPEditorController(clientId: id)
            try await Self.editHeaders(of: page)
            let (stored, writes) = (MCPService.shared.server(with: id)?.header, keychain.writeCount)
            try await Self.editHeaders(of: MCPEditorController(clientId: id))
            #expect(stored?.contains("X-B") == true && MCPService.shared.server(with: id)?.header == stored)
            #expect(keychain.writeCount == writes)
        }
    }

    // MARK: Read-only pages

    private static func withSupportPage<Page: UIViewController>(_: Page.Type, title: String.LocalizationValue, _ body: @MainActor (Page) throws -> Void) async throws {
        let support = SettingController.SettingContent.SupportController()
        let navigation = UINavigationController(rootViewController: support)
        try await withAsyncWindow(root: navigation, makeKey: true) { window, _ in
            window.layoutIfNeeded()
            let name = String(localized: title)
            try #require(views(ConfigurablePageView.self, in: support.view).first { $0.titleLabel.text == name }).openItem()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { navigation.topViewController is Page }
            let page = try #require(navigation.topViewController as? Page)
            window.layoutIfNeeded()
            try body(page)
        }
    }

    @Test
    func `the privacy policy is shown formatted and ends right below its last line`() async throws {
        try await Self.withSupportPage(MarkdownPageController.self, title: "Privacy Policy") { page in
            let text = try #require(Self.views(MarkdownTextView.self, in: page.view).first)
            let (width, height, content) = (text.bounds.width, text.bounds.height, page.scrollView.contentSize.height)
            #expect(width > 250 && height > 2000)
            #expect(abs(text.boundingSize(for: width).height - height) <= 1)
            #expect(content > height && content - height < 200)
        }
    }

    @Test
    func `the open source licenses wrap their lines and end right below the last one`() async throws {
        try await Self.withSupportPage(CodeEditorController.self, title: "Open Source Licenses") { page in
            // A failed expectation prints every value in it, and a text view prints its whole text.
            let (isEditable, isWrapped, length) = (page.textView.isEditable, page.textView.isLineWrappingEnabled, page.textView.text.count)
            let empty = Self.emptySpaceAtTheEnd(of: page.textView)
            #expect(!isEditable && length > 200)
            #expect(isWrapped)
            #expect(empty <= 40)
        }
    }

    @Test
    func `the editor keeps the room below the last line`() async throws {
        let page = CodeEditorController(language: "markdown", text: "Hello")
        try await withAsyncWindow(root: UINavigationController(rootViewController: page), makeKey: true) { window, _ in
            window.layoutIfNeeded()
            let (isEditable, empty) = (page.textView.isEditable, Self.emptySpaceAtTheEnd(of: page.textView))
            #expect(isEditable && empty >= 400)
        }
    }

    @Test
    func `the line numbers have the background of the page`() async throws {
        let page = CodeEditorController(language: "json", text: "{}")
        let initial = page.textView.theme
        try await ConvTest.waitUntil(timeout: .seconds(30)) { page.textView.theme !== initial }
        let colors = [initial, page.textView.theme].flatMap { [$0.gutterBackgroundColor, $0.gutterHairlineColor] }
        #expect(colors.allSatisfy { $0.cgColor.alpha == 0 })
    }

    // MARK: Done

    @Test
    func `the check mark that finishes a page is white only on the fill of system glass`() throws {
        let textEditor = TextEditorController(text: "Hello")
        let pages: [UIViewController] = [
            CodeEditorController(text: "Hello"),
            HTMLPreviewController(content: "<p>Hello</p>"),
            textEditor.rootController,
            ModelExchangeSelectionController(appName: "Demo", capabilities: [], multipleSelection: true),
        ]
        let plain = try #require(UIImage(systemName: "checkmark"))
        let expected = FloatingChrome.usesSystemGlass ? plain.withTintColor(.white, renderingMode: .alwaysOriginal) : plain
        for page in pages {
            page.loadViewIfNeeded()
            let done = try #require(page.navigationItem.rightBarButtonItems?.first)
            #expect(done.style == .done && done.image == expected, "\(type(of: page))")
        }
    }

    /// How far a text can be scrolled up beyond its last line.
    private static func emptySpaceAtTheEnd(of textView: RunestoneEditorView) -> CGFloat {
        textView.textContainerInset.bottom + textView.verticalOverscrollFactor * textView.bounds.height
    }
}
