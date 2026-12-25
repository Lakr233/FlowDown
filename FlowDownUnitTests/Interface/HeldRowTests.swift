import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import Storage
import Testing
import UIKit

/// A list in a data area of its own, beside nothing else.
@MainActor
enum SidebarBench {
    static func withList(_ count: Int = 6, _ body: @MainActor (_ view: ConversationSelectionView, _ ids: [Conversation.ID]) async throws -> Void) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await AppDataArea.withArea("sidebar-bench") { _ in
            let ids = (0 ..< count).map { FlowDownTestContext.makeConversation(title: "Row \($0)").id }
            try await settle()
            try await ArrivingConversationTests.withSidebar { view, _ in
                try await settle()
                #expect(Set(shown(in: view)) == Set(ids))
                try await body(view, ids)
            }
        }
    }

    /// Everything written so far is indexed, and what that published has reached the list: the list takes it 16 ms later
    /// on the same queue.
    static func settle() async throws {
        await DataAreaQueue.drainAllQueues()
        await ConversationManager.shared.files.activeReconciler?.drain()
        await AppDataArea.mainTurns()
        let isQuiet = ConvTest.Flag()
        let quiet = Publishers.CombineLatest(ConversationManager.shared.conversations, ChatSelection.shared.selection)
            .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
            .sink { _ in isQuiet.value = true }
        defer { quiet.cancel() }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { isQuiet.value }
        await AppDataArea.mainTurns()
    }

    static func shown(in view: ConversationSelectionView) -> [Conversation.ID] { view.dataSource.snapshot().itemIdentifiers }

    static func title(of id: Conversation.ID, in view: ConversationSelectionView) -> String? {
        view.dataSource.indexPath(for: id).flatMap { view.tableView.cellForRow(at: $0) as? ConversationSelectionView.Cell }?.titleLabel.text
    }
}

/// The list keeps still while the person has hold of a row: its buttons are out, it is dragged, or its menu is open.
@Suite(.serialized, .globalAppState)
@MainActor
struct HeldRowTests {
    enum Hold: CaseIterable { case swipe, drag, menu }

    /// Whether a drag runs is the table's to say, and it takes a finger. This adds nothing to a `UITableView`, so the
    /// list's own table can become one.
    private final class DraggedTable: UITableView {
        static var isDragging = false
        override var hasActiveDrag: Bool { Self.isDragging }
    }

    private final class DragSession: NSObject, UIDragSession {
        let items: [UIDragItem] = []
        var localContext: Any?
        let allowsMoveOperation = true
        let isRestrictedToDraggingApplication = false
        func location(in _: UIView) -> CGPoint { .zero }
        func hasItemsConforming(toTypeIdentifiers _: [String]) -> Bool { false }
        func canLoadObjects(ofClass _: any NSItemProviderReading.Type) -> Bool { false }
    }

    /// What UIKit does and tells the list, in its order.
    private func take(_ id: Conversation.ID, by hold: Hold = .swipe, in view: ConversationSelectionView) throws {
        let path = try #require(view.dataSource.indexPath(for: id))
        switch hold {
        case .swipe:
            open(path, of: view.tableView, delegate: view)
        case .drag:
            object_setClass(view.tableView, DraggedTable.self)
            DraggedTable.isDragging = true
        case .menu:
            view.menuHost.contextMenuWillDisplay(identifier: .conversation(id))
        }
    }

    private func letGo(by hold: Hold = .swipe, in view: ConversationSelectionView) {
        switch hold {
        case .swipe:
            close(view.tableView, delegate: view)
        case .drag:
            DraggedTable.isDragging = false
            (view as UITableViewDragDelegate).tableView?(view.tableView, dragSessionDidEnd: DragSession())
        case .menu:
            view.menuHost.contextMenuWillEnd()
        }
    }

    private func open(_ path: IndexPath, of table: UITableView, delegate: UITableViewDelegate) {
        table.setEditing(true, animated: false)
        delegate.tableView?(table, willBeginEditingRowAt: path)
    }

    private func close(_ table: UITableView, delegate: UITableViewDelegate) {
        table.setEditing(false, animated: false)
        delegate.tableView?(table, didEndEditingRowAt: nil)
    }

    private func button(_ edge: UIRectEdge = .right, of id: Conversation.ID, in view: ConversationSelectionView) throws -> UIContextualAction {
        let path = try #require(view.dataSource.indexPath(for: id))
        let configuration = edge == .right
            ? view.tableView(view.tableView, trailingSwipeActionsConfigurationForRowAt: path)
            : view.tableView(view.tableView, leadingSwipeActionsConfigurationForRowAt: path)
        return try #require(configuration?.actions.first)
    }

    /// What the button tells UIKit it has done.
    private func tap(_ button: UIContextualAction) -> Bool? {
        var isDone: Bool?
        button.handler(button, UIView()) { isDone = $0 }
        return isDone
    }

    private func rename(_ id: Conversation.ID, _ title: String) {
        ConversationManager.shared.editConversation(identifier: id) { $0.update(\.title, to: title) }
    }

    // MARK: Holding

    @Test(arguments: Hold.allCases)
    func `twenty updates wait while a row is held, and one brings the newest list when it is let go`(hold: Hold) async throws {
        try await SidebarBench.withList { view, ids in
            let order = SidebarBench.shown(in: view)
            let applied = view.fullRebuildCount
            try take(ids[2], by: hold, in: view)
            for number in 1 ... 20 {
                rename(ids[number % 6], "Newest \(number)")
                view.updateDataSource()
            }
            let added = FlowDownTestContext.makeConversation(title: "Added").id
            try await SidebarBench.settle()
            #expect(view.fullRebuildCount == applied, "nothing is applied under the finger")
            #expect(SidebarBench.shown(in: view) == order && SidebarBench.title(of: ids[2], in: view) == "Row 2")

            letGo(by: hold, in: view)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { view.fullRebuildCount > applied }
            try await SidebarBench.settle()
            #expect(view.fullRebuildCount == applied + 1)
            #expect(Set(SidebarBench.shown(in: view)) == Set(ids + [added]))
            view.layoutIfNeeded()
            #expect(ids.map { SidebarBench.title(of: $0, in: view) } == [18, 19, 20, 15, 16, 17].map { "Newest \($0)" })
        }
    }

    @Test
    func `a reply that starts while a row is swiped open turns its dot blue when the row is closed`() async throws {
        try await SidebarBench.withList { view, ids in
            let applied = view.fullRebuildCount
            var configured: [Conversation.ID] = []
            view.onCellConfigured = { configured.append($0) }
            try take(ids[2], in: view)
            ConversationSessionManager.shared.markSessionExecuting(ids[4])
            defer { ConversationSessionManager.shared.markSessionCompleted(ids[4]) }
            await AppDataArea.mainTurns()
            #expect(configured.isEmpty)
            letGo(in: view)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { configured == [ids[4]] }
            #expect(view.fullRebuildCount == applied, "only that row")
        }
    }

    @Test
    func `the dot goes when the reply was written and ended while a row was swiped open`() async throws {
        try await SidebarBench.withList { view, ids in
            @MainActor func dot() -> Bool? {
                view.dataSource.indexPath(for: ids[4]).flatMap { view.tableView.cellForRow(at: $0) as? ConversationSelectionView.Cell }
                    .map { !$0.statusDot.isHidden }
            }
            // A second try writes nothing at first, so nothing is published when it starts.
            ConversationSessionManager.shared.markSessionExecuting(ids[4])
            defer { ConversationSessionManager.shared.markSessionCompleted(ids[4]) }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { dot() == true }
            try take(ids[2], in: view)
            let conversations = ConversationManager.shared.conversations
            conversations.send(conversations.value)
            try await SidebarBench.settle()
            ConversationSessionManager.shared.markSessionCompleted(ids[4])
            await AppDataArea.mainTurns()
            #expect(dot() == true, "the list keeps still")
            letGo(in: view)
            try await SidebarBench.settle()
            #expect(dot() == false)
        }
    }

    @Test(arguments: Hold.allCases)
    func `the open conversation is the selected one again when another row is let go`(hold: Hold) async throws {
        try await SidebarBench.withList { view, ids in
            @MainActor func selected() -> [Conversation.ID] {
                (view.tableView.indexPathsForSelectedRows ?? []).compactMap { view.dataSource.itemIdentifier(for: $0) }
            }
            ChatSelection.shared.select(ids[1])
            try await SidebarBench.settle()
            let applied = view.fullRebuildCount
            for id in [ids[2], ids[4]] {
                try take(id, by: hold, in: view)
                #expect(selected() == (hold == .swipe ? [] : [ids[1]]), "control: UIKit clears it for the buttons")
                letGo(by: hold, in: view)
                await AppDataArea.mainTurns()
                #expect(selected() == [ids[1]])
            }
            #expect(view.fullRebuildCount == applied, "nothing in the list has changed")
        }
    }

    @Test
    func `opening the next row closes the first one, and the list goes on keeping still`() async throws {
        try await SidebarBench.withList { view, ids in
            let applied = view.fullRebuildCount
            let next = try #require(view.dataSource.indexPath(for: ids[4]))
            try take(ids[2], in: view)
            rename(ids[0], "Newest")
            try await SidebarBench.settle()
            let delegate: UITableViewDelegate = view
            delegate.tableView?(view.tableView, didEndEditingRowAt: view.dataSource.indexPath(for: ids[2]))
            delegate.tableView?(view.tableView, willBeginEditingRowAt: next)
            try await SidebarBench.settle()
            #expect(view.fullRebuildCount == applied)
            letGo(in: view)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { SidebarBench.title(of: ids[0], in: view) == "Newest" }
        }
    }

    // MARK: Letting Go

    @Test
    func `the list moves again when the table does not say that the row was closed`() async throws {
        try await SidebarBench.withList { view, ids in
            let applied = view.fullRebuildCount
            try take(ids[2], in: view)
            rename(ids[0], "First")
            try await SidebarBench.settle()
            #expect(view.fullRebuildCount == applied)
            view.tableView.setEditing(false, animated: false)
            rename(ids[1], "Second")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { SidebarBench.title(of: ids[1], in: view) == "Second" }
            #expect(SidebarBench.title(of: ids[0], in: view) == "First")

            // Taken off the screen with a row open: nobody closes it, and nothing is published.
            let window = try #require(view.window)
            try take(ids[2], in: view)
            let added = FlowDownTestContext.makeConversation(title: "Added").id
            try await SidebarBench.settle()
            #expect(!SidebarBench.shown(in: view).contains(added))
            view.removeFromSuperview()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { SidebarBench.shown(in: view).contains(added) }
            window.addSubview(view)
            #expect(!view.tableView.isEditing)
        }
    }

    @Test
    func `the row closes when its conversation is deleted elsewhere, and its button does nothing`() async throws {
        try await SidebarBench.withList { view, ids in
            let manager = ConversationManager.shared
            let button = try button(of: ids[2], in: view)
            try take(ids[2], in: view)
            manager.deleteConversation(identifier: ids[2])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !view.tableView.isEditing }
            #expect(tap(button) == false)
            #expect(Set(manager.conversations.value.keys) == Set(ids).subtracting([ids[2]]))
            letGo(in: view)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Set(SidebarBench.shown(in: view)) == Set(ids).subtracting([ids[2]]) }
        }
    }

    @Test
    func `another conversation opened elsewhere closes the row and is the selected one`() async throws {
        try await SidebarBench.withList { view, ids in
            @MainActor func selected() -> String? { view.tableView.indexPathForSelectedRow.flatMap { view.dataSource.itemIdentifier(for: $0) } }
            ChatSelection.shared.select(ids[0])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { selected() == ids[0] }
            try take(ids[2], in: view)
            ChatSelection.shared.select(ids[4])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !view.tableView.isEditing }
            letGo(in: view)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { selected() == ids[4] }
        }
    }

    @Test
    func `the list catches up when UIKit does not say that the row it was told to close is closed`() async throws {
        try await SidebarBench.withList { view, ids in
            try take(ids[2], in: view)
            ConversationManager.shared.deleteConversation(identifier: ids[2])
            try await SidebarBench.settle()
            #expect(!view.tableView.isEditing && Set(SidebarBench.shown(in: view)) == Set(ids).subtracting([ids[2]]))

            @MainActor func selected() -> String? { view.tableView.indexPathForSelectedRow.flatMap { view.dataSource.itemIdentifier(for: $0) } }
            try take(ids[3], in: view)
            ChatSelection.shared.select(ids[4])
            try await SidebarBench.settle()
            #expect(!view.tableView.isEditing && selected() == ids[4])
        }
    }

    @Test
    func `the end of one row leaves the next one, which is open already, known by its id`() async throws {
        try await SidebarBench.withList { view, ids in
            let first = try #require(view.dataSource.indexPath(for: ids[2]))
            try take(ids[2], in: view)
            try take(ids[4], in: view)
            let delegate: UITableViewDelegate = view
            delegate.tableView?(view.tableView, didEndEditingRowAt: first)
            #expect(view.menuHost.openSwipeID == .conversation(ids[4]))
            ConversationManager.shared.deleteConversation(identifier: ids[4])
            try await SidebarBench.settle()
            #expect(!view.tableView.isEditing, "deleted elsewhere: its row closes")
        }
    }

    // MARK: The Buttons

    @Test
    func `the delete button deletes its own conversation, and the row goes at once, when the list has changed underneath`() async throws {
        try await SidebarBench.withList { view, ids in
            let order = SidebarBench.shown(in: view)
            let button = try button(of: ids[2], in: view)
            try take(ids[2], in: view)
            let added = (0 ..< 3).map { FlowDownTestContext.makeConversation(title: "Added \($0)").id }
            ConversationManager.shared.deleteConversation(identifier: ids[5])
            try await SidebarBench.settle()
            #expect(SidebarBench.shown(in: view) == order)
            // The table is still open here: UIKit closes it as the row goes.
            #expect(tap(button) == true)
            let left = Set(ids + added).subtracting([ids[2], ids[5]])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { Set(SidebarBench.shown(in: view)) == left }
            #expect(Set(ConversationManager.shared.conversations.value.keys) == left)
        }
    }

    @Test
    func `a conversation pinned by swiping goes to the favourites at once`() async throws {
        try await SidebarBench.withList { view, ids in
            let applied = view.fullRebuildCount
            let button = try button(.left, of: ids[2], in: view)
            try take(ids[2], in: view)
            rename(ids[0], "Newest")
            try await SidebarBench.settle()
            #expect(view.fullRebuildCount == applied)
            #expect(tap(button) == true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) {
                view.dataSource.snapshot().sectionIdentifier(containingItem: ids[2]) == ConversationSelectionView.favoriteSectionDate
            }
        }
    }

    @Test
    func `the delete button asks first when the conversation got its first message after the row was opened`() async throws {
        try await SidebarBench.withList { view, ids in
            var asked = 0
            view.menuHost.confirmationPresenter = { _, _ in
                asked += 1
                return true
            }
            let button = try button(of: ids[2], in: view)
            try take(ids[2], in: view)
            let session = ConversationSessionManager.shared.session(for: ids[2])
            await session.waitUntilOpen()
            session.appendNewMessage(role: .user) { $0.update(\.document, to: "hello") }
            session.save()
            try await SidebarBench.settle()
            #expect(tap(button) == false && asked == 1)
            #expect(ConversationManager.shared.conversation(identifier: ids[2]) != nil)
        }
    }

    @Test
    func `a swiped row stays open when its conversation arrives from iCloud, and its button deletes that one`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await ArrivingConversationTests.withPending("held row") { pending in
            try await ArrivingConversationTests.withSidebar { view, _ in
                try await SidebarBench.settle()
                view.menuHost.confirmationPresenter = { _, confirm in
                    confirm()
                    return true
                }
                let button = try button(of: pending.id, in: view)
                try take(pending.id, in: view)
                try await pending.arrive()
                try await SidebarBench.settle()
                #expect(view.tableView.isEditing && SidebarBench.shown(in: view).contains(pending.id))
                _ = tap(button)
                letGo(in: view)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { SidebarBench.shown(in: view) == [pending.hereId] }
                #expect(ConversationManager.shared.conversation(identifier: pending.realId) == nil)
            }
        }
    }

    // MARK: Other Lists

    enum SettingsList: CaseIterable { case templates, models, servers }

    /// The page of `list` with one row in it at least. `add` makes one more, away from the page.
    private func withPage(
        of list: SettingsList,
        _ body: @MainActor (_ page: UIViewController & UITableViewDelegate, _ table: UITableView, _ add: @MainActor () -> Void) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        var cleanups: [@MainActor () -> Void] = []
        defer { cleanups.forEach { $0() } }
        func add() {
            switch list {
            case .templates:
                var template = ChatTemplate()
                template.name = "Held"
                ChatTemplateManager.shared.addTemplate(template)
                cleanups.append { ChatTemplateManager.shared.remove(for: template.id) }
            case .models:
                let model = ModelManager.shared.newCloudModel(profile: CloudModel(deviceId: Storage.deviceId))
                cleanups.append { ModelManager.shared.removeCloudModel(identifier: model.id) }
            case .servers:
                let server = MCPService.shared.create()
                cleanups.append { MCPService.shared.remove(server.id) }
            }
        }
        add()
        let controller: UIViewController & UITableViewDelegate
        let table: UITableView
        switch list {
        case .templates:
            let page = ChatTemplateListController()
            (controller, table) = (page, page.tableView)
        case .models:
            let page = SettingController.SettingContent.ModelController()
            (controller, table) = (page, page.tableView)
        case .servers:
            let page = SettingController.SettingContent.ToolsController()
            (controller, table) = (page, page.mcpTableView)
        }
        try await withAsyncWindow(root: controller) { window, _ in
            window.layoutIfNeeded()
            await AppDataArea.mainTurns()
            try await body(controller, table, add)
        }
    }

    private func rows(of table: UITableView) -> Int { (0 ..< table.numberOfSections).reduce(0) { $0 + table.numberOfRows(inSection: $1) } }

    @Test(arguments: SettingsList.allCases)
    func `the lists in the settings keep still while a row is swiped open`(list: SettingsList) async throws {
        try await withPage(of: list) { page, table, add in
            let before = rows(of: table)
            open(IndexPath(row: 0, section: 0), of: table, delegate: page)
            add()
            await AppDataArea.mainTurns(10)
            #expect(rows(of: table) == before)
            close(table, delegate: page)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { rows(of: table) == before + 1 }
        }
    }

    @Test(arguments: SettingsList.allCases)
    func `what was added with a row left open is in the list on the way back from its page`(list: SettingsList) async throws {
        try await withPage(of: list) { page, table, add in
            let before = rows(of: table)
            open(IndexPath(row: 0, section: 0), of: table, delegate: page)
            add()
            await AppDataArea.mainTurns(10)
            #expect(rows(of: table) == before)
            page.beginAppearanceTransition(false, animated: false)
            page.endAppearanceTransition()
            await AppDataArea.mainTurns(10)
            #expect(!table.isEditing && rows(of: table) == before + 1)
        }
    }

    /// `give` hands a list to the page the way its manager does, `shown` is what the page has.
    private func expectNewest<ID: Hashable>(
        kept: ID,
        newest: ID,
        on page: UITableViewDelegate,
        _ table: UITableView,
        shown: () -> [ID],
        give: ([ID]) -> Void,
    ) async {
        await AppDataArea.mainTurns(10)
        let before = shown()
        open(IndexPath(row: 0, section: 0), of: table, delegate: page)
        give(before + [kept])
        #expect(shown() == before)
        close(table, delegate: page)
        // No turn of the main queue in between: the list that was kept still waits.
        give(before + [newest])
        #expect(shown() == before + [newest])
        await AppDataArea.mainTurns()
        #expect(shown() == before + [newest])
    }

    @Test
    func `templates that change right after the row is let go are not replaced by the ones that waited`() async throws {
        try await withPage(of: .templates) { page, table, _ in
            let list = try #require(page as? ChatTemplateListController)
            await expectNewest(kept: UUID(), newest: UUID(), on: page, table) {
                list.dataSource.snapshot().itemIdentifiers
            } give: {
                list.reload(items: $0, animated: false)
            }
        }
    }

    @Test
    func `servers that change right after the row is let go are not replaced by the ones that waited`() async throws {
        try await withPage(of: .servers) { page, table, _ in
            let list = try #require(page as? SettingController.SettingContent.ToolsController)
            // The page gets its lists from `give` only: a server that cannot be reached makes the app send its own at any moment.
            list.mcpCancellables.removeAll()
            await expectNewest(kept: "kept", newest: "newest", on: page, table) {
                list.mcpDataSource.snapshot().itemIdentifiers.compactMap { if case let .server(id) = $0 { id } else { nil } }
            } give: {
                list.applyMCPServers($0)
            }
        }
    }

    // MARK: The Sidebar

    /// UIKit keeps a row it was not told to let go of, and opens it with the next tap on any row.
    @Test
    func `swiping a row takes the touch away from it, scrolling the list does not`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await withAsyncWindow { window, _ in
            let main = MainController()
            window.rootViewController = main
            window.layoutIfNeeded()
            let table = main.sidebar.conversationSelectionView.tableView
            let swipes = (table.gestureRecognizers ?? []).filter { $0 is UIPanGestureRecognizer && $0 !== table.panGestureRecognizer }
            #expect(swipes.map(\.cancelsTouchesInView) == [true])
            #expect(!table.panGestureRecognizer.cancelsTouchesInView)
        }
    }

    @Test
    func `hiding the sidebar closes the open row`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await withAsyncWindow { window, _ in
            let main = MainController()
            window.rootViewController = main
            window.layoutIfNeeded()
            main.isSidebarCollapsed = false
            let table = main.sidebar.conversationSelectionView.tableView
            table.setEditing(true, animated: false)
            main.isSidebarCollapsed = true
            #expect(!table.isEditing)
        }
    }
}
