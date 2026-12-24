import Foundation
import UIKit

/// Zero-decision renderer translating pure `MenuPlan` values into UIKit menus, swipe actions, and VoiceOver actions.
@MainActor
struct MenuRenderer {
    typealias DeferredFactory = (@escaping (@escaping ([UIMenuElement]) -> Void) -> Void) -> UIMenuElement

    /// Always uses `.uncached` so every open reflects live state.
    static let uncached: DeferredFactory = { provider in
        UIDeferredMenuElement.uncached(provider)
    }

    var deferredFactory: DeferredFactory
    var imageProvider: ((MenuPlanItem) -> UIImage?)?
    var perform: (MenuPlanItem) -> Void
    var resolvePending: (([MenuActionID]) async -> [MenuPlanNode])?

    init(
        deferredFactory: DeferredFactory? = nil,
        imageProvider: ((MenuPlanItem) -> UIImage?)? = nil,
        perform: @escaping (MenuPlanItem) -> Void,
        resolvePending: (([MenuActionID]) async -> [MenuPlanNode])? = nil,
    ) {
        self.deferredFactory = deferredFactory ?? MenuRenderer.uncached
        self.imageProvider = imageProvider
        self.perform = perform
        self.resolvePending = resolvePending
    }

    /// Renders the plan as a `UIMenu`.
    /// - Parameter inlineHeader: Pass `true` when returning `rendered.children` inside a
    ///   `UIDeferredMenuElement` for a bar/button menu, where UIKit cannot display the outer menu's
    ///   title. Context menus keep `false` so the header appears once on the outer menu.
    func menu(for plan: MenuPlan, inlineHeader: Bool = false) -> UIMenu {
        var inlineSections: [UIMenuElement] = []
        for section in plan.sections {
            let elements = renderNodes(section)
            guard !elements.isEmpty else { continue }
            let sectionTitle = (inlineHeader && inlineSections.isEmpty ? plan.header : nil) ?? ""
            inlineSections.append(UIMenu(title: sectionTitle, options: [.displayInline], children: elements))
        }
        return UIMenu(title: inlineHeader ? "" : (plan.header ?? ""), children: inlineSections)
    }

    /// - Parameter run: What a tap does instead of `perform`, and whether the button has done its work with that.
    func swipeConfiguration(
        for plan: MenuPlan,
        edge: MenuSurface = .trailingSwipe,
        run: ((MenuPlanItem) -> Bool)? = nil,
    ) -> UISwipeActionsConfiguration? {
        let items = plan.sections.flatMap { section in
            section.compactMap { node -> MenuPlanItem? in
                guard case let .item(item) = node, !item.isDisabled else { return nil }
                return item
            }
        }
        guard !items.isEmpty else { return nil }

        let orderedItems: [MenuPlanItem] = if edge == .trailingSwipe {
            items.filter(\.isDestructive) + items.filter { !$0.isDestructive }
        } else {
            items
        }

        let perform = self.perform
        let run = run ?? { item in
            perform(item)
            return !item.confirms
        }
        let actions = orderedItems.map { item -> UIContextualAction in
            let label = item.shortTitle?.isEmpty == false ? (item.shortTitle ?? item.title) : item.title
            let style: UIContextualAction.Style = item.isDestructive ? .destructive : .normal
            let action = UIContextualAction(style: style, title: label) { _, _, completion in
                completion(run(item))
            }
            if !item.symbol.isEmpty {
                action.image = UIImage(systemName: item.symbol)
            }
            action.accessibilityLabel = label
            if item.action == .favoriteConversation || item.action == .unfavoriteConversation {
                action.backgroundColor = .systemYellow
            }
            return action
        }

        let configuration = UISwipeActionsConfiguration(actions: actions)
        let hasDestructive = orderedItems.contains(where: \.isDestructive)
        configuration.performsFirstActionWithFullSwipe = !hasDestructive
        return configuration
    }

    func accessibilityActions(
        for plan: MenuPlan,
        excludingPrimary primaryAction: MenuActionID? = nil,
    ) -> [UIAccessibilityCustomAction] {
        var result: [UIAccessibilityCustomAction] = []
        let perform = self.perform

        for section in plan.sections {
            for node in section {
                switch node {
                case let .item(item):
                    guard !item.isDisabled, item.action != primaryAction else { continue }
                    let image = item.symbol.isEmpty ? nil : UIImage(systemName: item.symbol)
                    result.append(UIAccessibilityCustomAction(name: item.title, image: image) { _ in
                        perform(item)
                        return true
                    })
                case let .submenu(submenu):
                    guard submenu.action != primaryAction else { continue }
                    for subSection in submenu.sections {
                        for item in subSection where !item.isDisabled && item.action != primaryAction {
                            let image = item.symbol.isEmpty ? nil : UIImage(systemName: item.symbol)
                            let name = "\(submenu.title): \(item.title)"
                            result.append(UIAccessibilityCustomAction(name: name, image: image) { _ in
                                perform(item)
                                return true
                            })
                        }
                    }
                case let .pending(actionID, title):
                    guard actionID != primaryAction, let resolvePending else { continue }
                    let renderer = self
                    result.append(UIAccessibilityCustomAction(name: title) { _ in
                        Task { @MainActor in
                            let resolved = await resolvePending([actionID])
                            _ = renderer.runResolvedForVoiceOver(resolved)
                        }
                        return true
                    })
                }
            }
        }
        return result
    }

    /// Returns a runnable item only for a single enabled `.item` or a `.submenu` whose
    /// `firstPickIsDefault` is explicitly `true`. Picker submenus (`firstPickIsDefault == false`)
    /// always return `nil` so VoiceOver never silently picks an arbitrary option.
    func runnableAlone(_ node: MenuPlanNode) -> MenuPlanItem? {
        switch node {
        case let .item(item):
            return item.isDisabled ? nil : item
        case let .submenu(submenu):
            guard submenu.firstPickIsDefault else { return nil }
            for section in submenu.sections {
                if let firstEnabled = section.first(where: { !$0.isDisabled }) {
                    return firstEnabled
                }
            }
            return nil
        case .pending:
            return nil
        }
    }

    @discardableResult
    func runResolvedForVoiceOver(_ nodes: [MenuPlanNode]) -> Bool {
        guard nodes.count == 1, let only = nodes.first, let item = runnableAlone(only) else {
            return false
        }
        perform(item)
        return true
    }

    // MARK: - Private Rendering

    private func renderNodes(_ nodes: [MenuPlanNode]) -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        var pendingBatch: [MenuActionID] = []

        func flushPending() {
            guard !pendingBatch.isEmpty else { return }
            let actionIDs = pendingBatch
            pendingBatch.removeAll()
            guard let resolvePending else { return }
            let renderer = self
            let deferred = deferredFactory { completion in
                Task { @MainActor in
                    let resolved = await resolvePending(actionIDs)
                    completion(renderer.renderResolvedNonPendingNodes(resolved))
                }
            }
            elements.append(deferred)
        }

        for node in nodes {
            switch node {
            case let .item(item):
                flushPending()
                elements.append(renderItem(item))
            case let .submenu(submenu):
                flushPending()
                if let rendered = renderSubmenu(submenu) {
                    elements.append(rendered)
                }
            case let .pending(actionID, _):
                pendingBatch.append(actionID)
            }
        }
        flushPending()
        return elements
    }

    private func renderResolvedNonPendingNodes(_ nodes: [MenuPlanNode]) -> [UIMenuElement] {
        nodes.compactMap { node -> UIMenuElement? in
            switch node {
            case let .item(item):
                return renderItem(item)
            case let .submenu(submenu):
                return renderSubmenu(submenu)
            case .pending:
                return nil
            }
        }
    }

    func renderItem(_ item: MenuPlanItem) -> UIAction {
        var attributes: UIMenuElement.Attributes = []
        if item.isDestructive {
            attributes.insert(.destructive)
        }
        if item.isDisabled {
            attributes.insert(.disabled)
        }
        let image = imageProvider?(item) ?? (item.symbol.isEmpty ? nil : UIImage(systemName: item.symbol))
        let perform = self.perform
        return UIAction(
            title: item.title,
            subtitle: item.subtitle,
            image: image,
            attributes: attributes,
            state: item.isSelected ? .on : .off,
        ) { _ in
            perform(item)
        }
    }

    private func renderSubmenu(_ submenu: MenuPlanSubmenu) -> UIMenu? {
        let nonEmpty = submenu.sections.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        let image = submenu.symbol.isEmpty ? nil : UIImage(systemName: submenu.symbol)
        let children: [UIMenuElement] = if nonEmpty.count == 1 {
            nonEmpty[0].map(renderItem)
        } else {
            nonEmpty.map { section in
                UIMenu(title: "", options: [.displayInline], children: section.map(renderItem))
            }
        }
        return UIMenu(title: submenu.title, image: image, children: children)
    }
}
