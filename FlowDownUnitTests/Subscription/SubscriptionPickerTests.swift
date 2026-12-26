import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The models of subscriptions where one is chosen, and the pages of an account.
@Suite(.serialized, .globalAppState) @MainActor
struct SubscriptionPickerTests {
    typealias Source = SubscriptionAccountSourceTests

    private static func with(_ label: String, _ body: @MainActor (Source.Desk) async throws -> Void) async throws {
        try await Source.with("picker-\(label)") { desk in
            let shared = SubscriptionAccountSource.shared
            SubscriptionAccountSource.shared = desk.source
            defer { SubscriptionAccountSource.shared = shared }
            try await body(desk)
        }
    }

    private static func list(_ names: [String]) -> [String: Any] {
        ["models": names.map { ["slug": $0, "display_name": $0.uppercased(), "visibility": "list", "input_modalities": $0 == "text" ? ["text"] : ["text", "image"]] as [String: Any] }]
    }

    /// The titles, a menu's children in brackets.
    private static func outline(_ elements: [UIMenuElement]) -> [String] {
        elements.map { element in
            if let menu = element as? UIMenu { return "\(menu.title)[\(outline(menu.children).joined(separator: ", "))]" }
            return element.title + ((element as? UIAction)?.state == .on ? " ✓" : "")
        }
    }

    private static func picker(_ selection: String? = nil, needs capabilities: Set<ModelCapabilities> = []) -> [String] {
        outline(ModelManager.shared.buildModelSelectionMenu(currentSelection: selection, requiresCapabilities: capabilities) { _ in }).filter { $0.contains(plan) || $0.contains(signIn) }
    }

    private static let plan = String(localized: "Using \("ChatGPT") Plan"), usage = "[\(String(localized: "Manage Usage"))]", signIn = String(localized: "Sign In on This Device")

    @Test(.timeLimit(.minutes(1)))
    func `the picker lists the models that are on, under the plan they use`() async throws {
        try await Self.with("models") { desk in
            #expect(Self.picker().isEmpty)
            desk.server.update { $0.models = Self.list(["one", "two", "text"]) }
            let id = try await desk.signIn().accountID
            func model(_ name: String) -> String { Source.model(id, name) }
            let elements = ModelManager.shared.buildModelSelectionMenu(currentSelection: model("two")) { _ in }
            let place = try #require(elements.firstIndex { $0.title == Self.plan })
            #expect(Self.outline(Array(elements[place ... place + 1])) == ["\(Self.plan)[ONE, TWO ✓, TEXT]", Self.usage])
            #expect(Self.picker(needs: [.visual]) == ["\(Self.plan)[ONE, TWO]"])

            desk.source.setModel(model("one"), isOn: false, accountID: id)
            #expect(Self.picker() == ["\(Self.plan)[TWO, TEXT]"])
            for name in ["two", "text"] { desk.source.setModel(model(name), isOn: false, accountID: id) }
            #expect(Self.picker().isEmpty, "nothing to choose")
            _ = await desk.source.signOut(accountID: id)
            #expect(Self.picker().isEmpty, "nor anything to sign in for")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `four models and more go into a menu of their own`() async throws {
        try await Self.with("many") { desk in
            desk.server.update { $0.models = Self.list(["one", "two", "three", "four"]) }
            try await desk.signIn()
            #expect(Self.picker() == ["[ChatGPT[\(Self.plan)[ONE, TWO, THREE, FOUR], \(Self.usage)]]"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `more than eight enabled subscription models are not flattened to top level`() async throws {
        try await Self.with("cap-eight") { desk in
            let names = (1 ... 9).map { "m\($0)" }
            desk.server.update { $0.models = Self.list(names) }
            let id = try await desk.signIn().accountID
            // Ensure >2 groups so the flattening branch is eligible.
            let extra1 = SubscriptionAccounts.file(id: UUID().uuidString, provider: "kimi-code", email: "")
            let extra2 = SubscriptionAccounts.file(id: UUID().uuidString, provider: "opencode-go", email: "Work")
            desk.files.save(extra1)
            desk.files.save(extra2)
            let selected = Source.model(id, "m1")
            let elements = ModelManager.shared.buildModelSelectionMenu(currentSelection: selected) { _ in }
            let topLevelActions = elements.compactMap { $0 as? UIAction }
            #expect(!topLevelActions.contains { $0.title == "M1" }, "9 models must remain in their submenu instead of flattening")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `an account that is not signed in here offers just that`() async throws {
        try await Self.with("signed-out") { desk in
            let id = try await desk.signIn().accountID
            _ = await desk.source.signOut(accountID: id)
            #expect(Self.picker() == ["ChatGPT[\(Self.signIn)]"])

            // One another device added, whose list is not known yet, is there to sign in to as well.
            var file = SubscriptionAccounts.file()
            file.models = []
            desk.files.save(file)
            #expect(Self.picker() == ["ChatGPT[\(Self.signIn)]", "ChatGPT[\(Self.signIn)]"])
        }
    }

    /// Everything a page says, from top to bottom.
    @MainActor private static func texts(_ view: UIView) -> [String] {
        view.subviews.flatMap { ($0 as? UILabel).flatMap(\.text).map { [$0] } ?? texts($0) }
    }

    @MainActor private static func switches(_ view: UIView) -> [UISwitch] {
        view.subviews.flatMap { ($0 as? UISwitch).map { [$0] } ?? switches($0) }
    }

    @Test(.timeLimit(.minutes(1)))
    func `the page of an account follows its sign-in`() async throws {
        try await Self.with("page") { desk in
            desk.server.update { $0.models = Self.list(["one"]) }
            let id = try await desk.signIn().accountID
            try await withAsyncWindow(root: UINavigationController(rootViewController: SubscriptionAccountController(accountID: id))) { _, root in
                let page = try #require((root as? UINavigationController)?.topViewController)
                page.loadViewIfNeeded()
                @MainActor func shows(_ text: String) -> Bool { Self.texts(page.view).contains { $0.contains(text) } }
                #expect(shows("a+b@example.com") && shows(Self.plan) && shows("ONE") && shows(String(localized: "Sign Out")) && !shows(Self.signIn))
                #expect(Self.switches(page.view).map(\.accessibilityLabel) == ["ONE"])
                _ = await desk.source.signOut(accountID: id)
                await desk.expectSoon("signed out") { shows(Self.signIn) && !shows(String(localized: "Sign Out")) && !shows(Self.plan) }
                #expect(shows("ONE") && shows(String(localized: "Remove Account")))
                try await desk.signIn(id)
                await desk.expectSoon("signed in") { !shows(Self.signIn) && shows(Self.plan) }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `the model list has a row for an account and not one for each of its models`() async throws {
        try await Self.with("list") { desk in
            desk.server.update { $0.models = Self.list(["one", "two"]) }
            let id = try await desk.signIn().accountID
            let controller = SettingController.SettingContent.ModelController()
            controller.loadViewIfNeeded()
            @MainActor func rows() -> [String] { controller.dataSource.snapshot().itemIdentifiers(inSection: .subscription).map(\.identifier) }
            await desk.expectSoon("the row") { controller.dataSource.snapshot().sectionIdentifiers.first == .subscription && rows() == [id] }
            let models = controller.dataSource.snapshot().itemIdentifiers.map(\.identifier)
            #expect(!models.contains { SubscriptionModels.isSubscriptionModel($0) })
            _ = await desk.source.remove(accountID: id)
            await desk.expectSoon("gone") { !controller.dataSource.snapshot().sectionIdentifiers.contains(.subscription) }
        }
    }

    @Test
    func `somebody with a subscription is not greeted as if there were no model`() async throws {
        try await Self.with("welcome") { desk in
            let others = WelcomeExperience.hasExistingModel(cloudModels: ModelManager.shared.cloudModels.value, localModelCount: ModelManager.shared.localModels.value.count)
            #expect(WelcomeExperience.hasExistingModel == others)
            desk.files.save(SubscriptionAccounts.file())
            #expect(WelcomeExperience.hasExistingModel)
        }
    }
}
