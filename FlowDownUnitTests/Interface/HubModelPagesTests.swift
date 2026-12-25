@testable import FlowDown
import Foundation
import Testing
import UIKit

/// The pages of a model to download show one progress each.
@Suite(.serialized, .globalAppState)
@MainActor
struct HubModelPagesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    /// Holds the list of files and the model card until told to give them. The card is missing, and the only file stops
    /// after a quarter.
    private final class HeldTransport: HubTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var given: Set<String> = []
        private func give(_ answer: String) { lock.withLock { _ = given.insert(answer) } }
        func giveFiles() { give("files") }
        func giveCard() { give("card") }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let answer = url.path.hasSuffix("repo/files") ? "files" : "card"
            while !lock.withLock({ given.contains(answer) }) { try await Task.sleep(for: .milliseconds(10)) }
            let body = answer == "files" ? HubFixture.modelScopeFiles([("model.safetensors", Data(count: 1000))]) : Data()
            return (body, HTTPURLResponse(url: url, statusCode: answer == "files" ? 200 : 404, httpVersion: nil, headerFields: nil)!)
        }

        func download(_: URLRequest, to _: URL, resumingFrom _: Int64, onLength: @escaping (Int64) -> Void) async throws {
            while true {
                onLength(250)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private static func model() -> HubModelSummary {
        HubModelSummary(source: .modelScope, id: "mlx-community/one-progress-\(UUID().uuidString.prefix(8))", author: "mlx-community", downloads: 1, task: "text-generation")
    }

    private static func views<V: UIView>(_: V.Type, in root: UIView) -> [V] {
        root.isHidden ? [] : [root as? V].compactMap(\.self) + root.subviews.flatMap { views(V.self, in: $0) }
    }

    private static func spinners(in root: UIView) -> [UIActivityIndicatorView] { views(UIActivityIndicatorView.self, in: root).filter(\.isAnimating) }
    private static func bars(in root: UIView) -> [UIView] { views(UIView.self, in: root).filter { $0.isAccessibilityElement && $0.accessibilityTraits.contains(.updatesFrequently) } }
    private static func texts(in root: UIView) -> [String] { views(UILabel.self, in: root).compactMap(\.text) }

    private static func moves(_ view: UIView) -> Bool {
        views(UIView.self, in: view).contains { $0.layer.animation(forKey: "shimmer") != nil || $0.layer.mask?.animation(forKey: "shimmer") != nil }
    }

    @Test
    func `the page of a running download shows its bar only, with a number once there is one`() async throws {
        let transport = HeldTransport()
        let page = HubModelDownloadProgressController(model: Self.model(), transport: transport)
        try await withAsyncWindow(makeKey: true) { _, presenter in
            await withCheckedContinuation { continuation in presenter.present(page, animated: false) { continuation.resume() } }
            page.view.layoutIfNeeded()
            #expect(Self.spinners(in: page.view).isEmpty, "a spinner beside the bar")
            #expect(Self.bars(in: page.view).count == 1)
            let bar = try #require(Self.bars(in: page.view).first)
            #expect(bar.bounds.width > 100 && bar.accessibilityLabel == String(localized: "Downloading Model"))
            #expect(bar.accessibilityValue == String(localized: "Loading..."))
            #expect(Self.moves(bar) == !UIAccessibility.isReduceMotionEnabled, "nothing says that it still runs")
            try await Task.sleep(for: .milliseconds(200))
            #expect(!Self.texts(in: page.view).contains { $0.contains("%") }, "\(Self.texts(in: page.view))")

            transport.giveFiles()
            try await ConvTest.waitUntil { Self.texts(in: page.view).contains { $0.hasPrefix("25%") } }
            #expect(Self.spinners(in: page.view).isEmpty && Self.bars(in: page.view) == [bar])
            #expect(bar.accessibilityValue == 0.25.formatted(.percent) && !Self.moves(bar))
            page.view.layoutIfNeeded()
            let fill = try #require(bar.subviews.first)
            #expect(abs(fill.frame.intersection(bar.bounds).width - bar.bounds.width / 4) <= 1, "\(fill.frame) in \(bar.bounds)")

            let cancel = try #require(Self.views(UIButton.self, in: page.view).first { $0.title(for: .normal) == String(localized: "Cancel") })
            cancel.sendActions(for: .touchUpInside)
            try await ConvTest.waitUntil { page.downloader.snapshot.error != nil || page.downloader.snapshot.phase == .cancelled }
            try await ConvTest.waitUntil { presenter.presentedViewController == nil }
        }
    }

    @Test
    func `the page of a model shows a grey Download while its size is not known, and one spinner for its card`() async throws {
        let transport = HeldTransport()
        let page = HubModelDetailController(model: Self.model(), transport: transport)
        let navigation = UINavigationController(rootViewController: page)
        try await withAsyncWindow(root: navigation, makeKey: true) { window, _ in
            window.layoutIfNeeded()
            try await ConvTest.waitUntil { page.navigationItem.rightBarButtonItem != nil }
            navigation.view.layoutIfNeeded()
            let waiting = try #require(page.navigationItem.rightBarButtonItem)
            #expect(waiting.customView == nil && !waiting.isEnabled && waiting.title == String(localized: "Download"))
            #expect(Self.spinners(in: navigation.view) == [page.indicator])

            transport.giveFiles()
            try await ConvTest.waitUntil { page.downloadSize != nil }
            navigation.view.layoutIfNeeded()
            let ready = try #require(page.navigationItem.rightBarButtonItem)
            let size = ByteCountFormatter.string(fromByteCount: 1000, countStyle: .file)
            #expect(ready.customView == nil && ready.isEnabled && ready.title == String(localized: "Download (\(size))"))
            #expect(Self.spinners(in: navigation.view) == [page.indicator])

            transport.giveCard()
            try await ConvTest.waitUntil { Self.spinners(in: navigation.view).isEmpty }
        }
    }

    /// Answers a search on Hugging Face with the models whose name has the word in it.
    private final class SearchTransport: HubTransport, @unchecked Sendable {
        static let models = ["mlx-community/first-model", "mlx-community/second-model"]

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let word = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "search" }?.value
            let found = Self.models.filter { word.map($0.contains) ?? true }.map { ["id": $0] }
            return try (JSONSerialization.data(withJSONObject: found), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func download(_: URLRequest, to _: URL, resumingFrom _: Int64, onLength _: @escaping (Int64) -> Void) async throws {}
    }

    @Test
    func `cancelling the search for a model to download brings the whole list back`() async throws {
        let page = HubModelDownloadController(source: .huggingFace, transport: SearchTransport())
        let navigation = UINavigationController(rootViewController: page)
        func shown() -> [String] { page.dataSource.snapshot().itemIdentifiers.map(\.id) }
        try await withAsyncWindow(root: navigation, makeKey: true) { window, _ in
            // In a window that is not drawn, an alert is taken down again as soon as it is presented.
            window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
            window.layoutIfNeeded()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { shown() == SearchTransport.models }
            // The page opens with a warning, which has to go before the search can open.
            try await ConvTest.waitUntil(timeout: .seconds(30)) { navigation.presentedViewController?.isBeingPresented == false }
            await withCheckedContinuation { continuation in navigation.dismiss(animated: false) { continuation.resume() } }

            let search = try #require(page.navigationItem.searchController)
            search.isActive = true
            try await ConvTest.waitUntil(timeout: .seconds(30)) { search.presentingViewController != nil && !search.isBeingPresented }
            search.searchBar.text = "second"
            page.searchBar(search.searchBar, textDidChange: "second")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { shown() == ["mlx-community/second-model"] }

            search.isActive = false
            try await ConvTest.waitUntil(timeout: .seconds(30)) { search.presentingViewController == nil }
            try? await ConvTest.waitUntil { shown() == SearchTransport.models }
            let (word, models) = (search.searchBar.text ?? "", shown())
            #expect(word.isEmpty && models == SearchTransport.models)
        }
    }
}
