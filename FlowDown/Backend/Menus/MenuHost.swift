import AlertController
import Foundation
import UIKit

extension UIViewController {
    /// Returns the topmost non-dismissing presented controller that is currently attached to a window.
    @MainActor
    var topPresentableController: UIViewController? {
        var current: UIViewController = self
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        guard !current.isBeingDismissed, current.viewIfLoaded?.window != nil else {
            return nil
        }
        return current
    }

    /// Presents `viewControllerToPresent` from the topmost live presented controller,
    /// avoiding silent UIKit drops or exceptions on detached or dismissing controllers.
    @MainActor
    @discardableResult
    func presentOnTop(
        _ viewControllerToPresent: UIViewController,
        animated: Bool = true,
        completion: (() -> Void)? = nil,
    ) -> Bool {
        guard let presenter = topPresentableController else {
            return false
        }
        presenter.present(viewControllerToPresent, animated: animated, completion: completion)
        return true
    }
}

/// Central host bridging UIKit screens to the pure `MenuPlanner` and `MenuRenderer`.
@MainActor
final class MenuHost {
    weak var viewController: UIViewController?
    var viewControllerProvider: (@MainActor () -> UIViewController?)?
    var place: MenuPlace
    var deferredFactory: MenuRenderer.DeferredFactory
    var imageProvider: ((MenuPlanItem) -> UIImage?)?
    var performer: (MenuPlanItem, MenuSubject) -> Void
    var resolvePending: (([MenuActionID], MenuSubject) async -> [MenuPlanNode])?
    var confirmationPresenter: ((MenuConfirmation, @escaping @MainActor () -> Void) -> Bool)?

    private(set) var isShowingContextMenu = false
    private(set) var openContextMenuID: MenuItemID?
    private var afterCloseQueue: [@MainActor () -> Void] = []

    var resolvedViewController: UIViewController? {
        viewController ?? viewControllerProvider?()
    }

    init(
        viewController: UIViewController? = nil,
        viewControllerProvider: (@MainActor () -> UIViewController?)? = nil,
        place: MenuPlace,
        deferredFactory: MenuRenderer.DeferredFactory? = nil,
        imageProvider: ((MenuPlanItem) -> UIImage?)? = nil,
        performer: @escaping (MenuPlanItem, MenuSubject) -> Void = { _, _ in },
        resolvePending: (([MenuActionID], MenuSubject) async -> [MenuPlanNode])? = nil,
    ) {
        self.viewController = viewController
        self.viewControllerProvider = viewControllerProvider
        self.place = place
        self.deferredFactory = deferredFactory ?? MenuRenderer.uncached
        self.imageProvider = imageProvider
        self.performer = performer
        self.resolvePending = resolvePending
    }

    // MARK: - Context Menu Lifecycle Freeze

    func contextMenuWillDisplay(identifier: MenuItemID?) {
        isShowingContextMenu = true
        openContextMenuID = identifier
    }

    func contextMenuWillEnd() {
        isShowingContextMenu = false
        openContextMenuID = nil
        let queued = afterCloseQueue
        afterCloseQueue.removeAll()
        for work in queued {
            work()
        }
    }

    func afterContextMenuCloses(_ work: @escaping @MainActor () -> Void) {
        if isShowingContextMenu {
            afterCloseQueue.append(work)
        } else {
            work()
        }
    }

    func dismissContextMenu(
        in interaction: UIContextMenuInteraction?,
        ifRowIsGone isPresent: (MenuItemID) -> Bool,
    ) {
        guard isShowingContextMenu, let openID = openContextMenuID, !isPresent(openID) else {
            return
        }
        interaction?.dismissMenu()
    }

    func dismissContextMenu(
        in tableView: UITableView,
        ifRowIsGone isPresent: (MenuItemID) -> Bool,
    ) {
        dismissContextMenu(in: tableView.contextMenuInteraction, ifRowIsGone: isPresent)
    }

    func dismissContextMenu(
        in collectionView: UICollectionView,
        ifRowIsGone isPresent: (MenuItemID) -> Bool,
    ) {
        dismissContextMenu(in: collectionView.contextMenuInteraction, ifRowIsGone: isPresent)
    }

    // MARK: - Confirmation & Execution

    @discardableResult
    func presentConfirmation(
        _ confirmation: MenuConfirmation,
        onConfirm: @escaping @MainActor () -> Void,
    ) -> Bool {
        if let confirmationPresenter {
            return confirmationPresenter(confirmation, onConfirm)
        }
        let alert = AlertViewController(
            title: String.LocalizationValue("\(confirmation.title)"),
            message: String.LocalizationValue("\(confirmation.message)"),
        ) { context in
            context.allowSimpleDispose()
            context.addAction(title: String.LocalizationValue("\(confirmation.cancelTitle)")) {
                context.dispose()
            }
            context.addAction(title: String.LocalizationValue("\(confirmation.confirmTitle)"), attribute: .accent) {
                context.dispose {
                    onConfirm()
                }
            }
        }
        return resolvedViewController?.presentOnTop(alert, animated: true) ?? false
    }

    func execute(_ item: MenuPlanItem, subject: MenuSubject) {
        guard !item.isDisabled else { return }
        if item.confirms, let confirmation = item.confirmation {
            let perform = performer
            presentConfirmation(confirmation) {
                perform(item, subject)
            }
        } else {
            performer(item, subject)
        }
    }

    // MARK: - Surface Builders

    func contextMenuConfiguration(
        for subject: MenuSubject,
        id: MenuItemID,
        facts: @escaping @MainActor () -> MenuFacts,
        previewProvider: UIContextMenuContentPreviewProvider? = nil,
        preferredElementOrder: UIContextMenuConfiguration.ElementOrder = .automatic,
    ) -> UIContextMenuConfiguration? {
        let plan = MenuPlanner.plan(
            subject: subject,
            place: place,
            surface: .contextMenu,
            facts: facts(),
        )
        guard !plan.isEmpty else { return nil }
        let configuration = UIContextMenuConfiguration(
            identifier: id.nsStringIdentifier,
            previewProvider: previewProvider,
        ) { [weak self] _ in
            guard let self else { return nil }
            return makeRenderer(for: subject).menu(for: plan)
        }
        if preferredElementOrder != .automatic {
            configuration.preferredMenuElementOrder = preferredElementOrder
        }
        return configuration
    }

    func barButtonMenu(
        for subject: MenuSubject,
        facts: @escaping @MainActor () -> MenuFacts,
    ) -> UIMenu {
        barButtonMenu(subject: { subject }, facts: facts)
    }

    /// Builds an `.uncached` deferred bar button menu whose subject is evaluated live on every open.
    func barButtonMenu(
        subject subjectProvider: @escaping @MainActor () -> MenuSubject?,
        facts: @escaping @MainActor () -> MenuFacts,
    ) -> UIMenu {
        let element = deferredFactory { [weak self] completion in
            guard let self, let resolvedSubject = subjectProvider() else {
                completion([])
                return
            }
            let plan = MenuPlanner.plan(
                subject: resolvedSubject,
                place: place,
                surface: .barButton,
                facts: facts(),
            )
            guard !plan.isEmpty else {
                completion([])
                return
            }
            let rendered = makeRenderer(for: resolvedSubject).menu(for: plan, inlineHeader: true)
            completion(rendered.children)
        }
        return UIMenu(title: "", children: [element])
    }

    func attachButtonMenu(
        to button: UIButton,
        subject: @escaping @MainActor () -> MenuSubject?,
        facts: @escaping @MainActor () -> MenuFacts,
        place: (@MainActor () -> MenuPlace)? = nil,
    ) {
        let element = deferredFactory { [weak self] completion in
            guard let self, let resolvedSubject = subject() else {
                completion([])
                return
            }
            let activePlace = place?() ?? self.place
            self.place = activePlace
            let plan = MenuPlanner.plan(
                subject: resolvedSubject,
                place: activePlace,
                surface: .barButton,
                facts: facts(),
            )
            guard !plan.isEmpty else {
                completion([])
                return
            }
            let rendered = makeRenderer(for: resolvedSubject).menu(for: plan, inlineHeader: true)
            completion(rendered.children)
        }
        button.menu = UIMenu(title: "", children: [element])
    }

    func detachButtonMenu(from button: UIButton) {
        button.menu = nil
    }

    /// Attaches a single live uncached deferred menu to `button` so opening always reflects current state
    /// without reassigning `button.menu` repeatedly.
    static func attachDeferredButtonMenu(
        to button: UIButton,
        showsMenuAsPrimaryAction: Bool = true,
        elements: @escaping @MainActor () -> [UIMenuElement],
    ) {
        DeferredButtonMenuHost.attachUncached(
            to: button,
            showsMenuAsPrimaryAction: showsMenuAsPrimaryAction,
            elements: elements,
        )
    }

    /// Creates a Duo-ready bar button item backed by an `.uncached` deferred menu evaluated on every open.
    static func barButtonItem(
        title: String,
        symbol: String? = nil,
        accessibilityLabel: String? = nil,
        priority: DuoBarPriority = .standard,
        menuTitle: String = "",
        elements: @escaping @MainActor () -> [UIMenuElement],
    ) -> UIBarButtonItem {
        let menu = UIMenu(title: menuTitle, children: [
            UIDeferredMenuElement.uncached { completion in
                completion(elements())
            },
        ])
        return UIBarButtonItem.duoItem(
            title: title,
            symbol: symbol,
            accessibilityLabel: accessibilityLabel,
            priority: priority,
            menu: menu,
        )
    }

    /// Creates a Duo-ready bar button item carrying a pre-built deferred `UIMenu` (for example from `barButtonMenu`).
    static func barButtonItem(
        title: String,
        symbol: String? = nil,
        accessibilityLabel: String? = nil,
        priority: DuoBarPriority = .standard,
        menu: UIMenu,
    ) -> UIBarButtonItem {
        UIBarButtonItem.duoItem(
            title: title,
            symbol: symbol,
            accessibilityLabel: accessibilityLabel,
            priority: priority,
            menu: menu,
        )
    }

    /// Attaches a deferred menu once onto an existing `UIBarButtonItem` (for example editor action buttons).
    static func attachMenu(_ menu: UIMenu, to item: UIBarButtonItem) {
        item.menu = menu
    }

    /// Builds a `UIContextMenuConfiguration` carrying a non-nil `MenuItemID` for lightweight custom menus.
    static func makeContextMenuConfiguration(
        identifier: MenuItemID,
        previewProvider: UIContextMenuContentPreviewProvider? = nil,
        buildMenu: @escaping @MainActor () -> UIMenu?,
    ) -> UIContextMenuConfiguration {
        UIContextMenuConfiguration(
            identifier: identifier.nsStringIdentifier,
            previewProvider: previewProvider,
        ) { _ in
            buildMenu()
        }
    }

    /// Refreshes an already-open `.keepsMenuPresented` button menu in place without reassigning `button.menu`.
    static func refreshVisibleButtonMenu(
        on button: UIButton,
        elements: @escaping @MainActor () -> [UIMenuElement],
    ) {
        button.contextMenuInteraction?.updateVisibleMenu { _ in
            UIMenu(children: elements())
        }
    }

    func leadingSwipeActions(
        for subject: MenuSubject,
        facts: MenuFacts,
    ) -> UISwipeActionsConfiguration? {
        let plan = MenuPlanner.plan(
            subject: subject,
            place: place,
            surface: .leadingSwipe,
            facts: facts,
        )
        return makeRenderer(for: subject).swipeConfiguration(for: plan, edge: .leadingSwipe)
    }

    func trailingSwipeActions(
        for subject: MenuSubject,
        facts: MenuFacts,
    ) -> UISwipeActionsConfiguration? {
        let plan = MenuPlanner.plan(
            subject: subject,
            place: place,
            surface: .trailingSwipe,
            facts: facts,
        )
        return makeRenderer(for: subject).swipeConfiguration(for: plan, edge: .trailingSwipe)
    }

    func accessibilityCustomActions(
        for subject: MenuSubject,
        facts: MenuFacts,
        excludingPrimary primaryAction: MenuActionID? = nil,
    ) -> [UIAccessibilityCustomAction] {
        let plan = MenuPlanner.plan(
            subject: subject,
            place: place,
            surface: .voiceOver,
            facts: facts,
        )
        return makeRenderer(for: subject).accessibilityActions(for: plan, excludingPrimary: primaryAction)
    }

    // MARK: - Private

    func makeRenderer(for subject: MenuSubject) -> MenuRenderer {
        let pendingResolver: (([MenuActionID]) async -> [MenuPlanNode])? = resolvePending.map { resolver in
            { actionIDs in
                await resolver(actionIDs, subject)
            }
        }
        return MenuRenderer(
            deferredFactory: deferredFactory,
            imageProvider: imageProvider,
            perform: { [weak self] item in
                self?.execute(item, subject: subject)
            },
            resolvePending: pendingResolver,
        )
    }
}
