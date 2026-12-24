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

    /// The table of a list that changes by itself and has rows to swipe or drag.
    weak var rowTable: UITableView?
    private(set) var openSwipeID: MenuItemID?
    /// A swipe button has done its work: its row may go now, UIKit only closes it as it goes.
    private(set) var isSwipeDone = false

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
        runWaitingWork()
    }

    private func runWaitingWork() {
        guard !isHoldingRow else { return }
        let queued = afterCloseQueue
        afterCloseQueue.removeAll()
        for work in queued {
            work()
        }
    }

    /// Runs `work` when no row is held any more: its context menu, its swipe buttons and the drag are over.
    func afterContextMenuCloses(_ work: @escaping @MainActor () -> Void) {
        if isHoldingRow {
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
        if let openSwipeID, !isPresent(openSwipeID) { closeSwipe() }
    }

    func dismissContextMenu(
        in collectionView: UICollectionView,
        ifRowIsGone isPresent: (MenuItemID) -> Bool,
    ) {
        dismissContextMenu(in: collectionView.contextMenuInteraction, ifRowIsGone: isPresent)
    }

    // MARK: - Swipe & Drag Freeze

    /// True while the person has hold of a row: its context menu or its swipe buttons are open, or it is dragged. A
    /// change to the list would take the row away from under the finger. The table is asked each time, because it does
    /// not always say when a swipe is over.
    var isHoldingRow: Bool {
        if isShowingContextMenu { return true }
        guard let rowTable, rowTable.window != nil else { return false }
        if rowTable.hasActiveDrag { return true }
        guard !isSwipeDone else { return false }
        return rowTable.isEditing || openSwipeID != nil && rowTable.visibleCells.contains(where: \.configurationState.isSwiped)
    }

    func swipeWillOpen(identifier: MenuItemID?) {
        openSwipeID = identifier
        isSwipeDone = false
    }

    func closeSwipe() {
        openSwipeID = nil
        rowTable?.setEditing(false, animated: true)
        catchUpSoon()
    }

    /// A swipe or a drag is over: of the row `identifier`, or nobody can say which. The next row may be open already.
    func rowWasLetGo(identifier: MenuItemID? = nil) {
        if isSwipeDone || identifier == nil || identifier == openSwipeID { openSwipeID = nil }
        isSwipeDone = false
        catchUpSoon()
    }

    /// UIKit still works on the row when it says that it was let go.
    private func catchUpSoon() {
        DispatchQueue.main.async { [weak self] in self?.runWaitingWork() }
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

    /// `row` gives the row as it is now. It is asked again when a button is tapped: the list keeps still meanwhile, what
    /// it shows does not.
    func leadingSwipeActions(for row: @escaping @MainActor () -> (subject: MenuSubject, facts: MenuFacts)?) -> UISwipeActionsConfiguration? {
        swipeActions(.leadingSwipe, for: row)
    }

    func trailingSwipeActions(for row: @escaping @MainActor () -> (subject: MenuSubject, facts: MenuFacts)?) -> UISwipeActionsConfiguration? {
        swipeActions(.trailingSwipe, for: row)
    }

    private func swipeActions(
        _ surface: MenuSurface,
        for row: @escaping @MainActor () -> (subject: MenuSubject, facts: MenuFacts)?,
    ) -> UISwipeActionsConfiguration? {
        guard let (subject, facts) = row() else { return nil }
        let plan = MenuPlanner.plan(subject: subject, place: place, surface: surface, facts: facts)
        return makeRenderer(for: subject).swipeConfiguration(for: plan, edge: surface) { [weak self] item in
            guard let self, let (subject, facts) = row() else { return false }
            let items = MenuPlanner.plan(subject: subject, place: place, surface: surface, facts: facts).sections.joined()
            for case let .item(now) in items where now.action == item.action && !now.isDisabled {
                execute(now, subject: subject)
                guard !now.confirms else { return false }
                isSwipeDone = true
                DispatchQueue.main.async { [weak self] in self?.runWaitingWork() }
                return true
            }
            return false
        }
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
