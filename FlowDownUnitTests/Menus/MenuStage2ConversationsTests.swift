@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import Storage
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct MenuStage2ConversationsTests {
    // MARK: - Helpers

    private func makeTestConversation(title: String, withMessage: Bool = false, isFavorite: Bool = false) -> Conversation {
        let conv = ConversationManager.shared.createNewConversation {
            $0.update(\.title, to: title)
            $0.update(\.isFavorite, to: isFavorite)
            $0.update(\.shouldAutoRename, to: false)
        }
        if withMessage {
            let session = ConversationSessionManager.shared.session(for: conv.id)
            session.appendNewMessage(role: .user) {
                $0.update(\.document, to: "Stage 2 test message for \(title)")
            }
            session.save()
        }
        return ConversationManager.shared.conversation(identifier: conv.id) ?? conv
    }

    private func collectActionTitles(_ element: UIMenuElement) -> [String] {
        if let menu = element as? UIMenu {
            return menu.children.flatMap(collectActionTitles)
        }
        if let action = element as? UIAction {
            return [action.title]
        }
        return []
    }

    private func collectSubmenuTitles(_ element: UIMenuElement) -> [String] {
        guard let menu = element as? UIMenu else { return [] }
        var titles: [String] = []
        if !menu.options.contains(.displayInline), !menu.title.isEmpty {
            titles.append(menu.title)
        }
        for child in menu.children {
            titles.append(contentsOf: collectSubmenuTitles(child))
        }
        return titles
    }

    // MARK: - 1. ConversationSelectionView Context Menu, Freeze, Swipes & VoiceOver

    @Test
    func conversationSelectionViewContextMenuFreezeSwipesAndReadOnlyGuard() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let emptyConv = makeTestConversation(title: "S2 Empty \(UUID().uuidString.prefix(6))", withMessage: false)
        let filledConv = makeTestConversation(title: "S2 Filled \(UUID().uuidString.prefix(6))", withMessage: true)
        let extraConv = makeTestConversation(title: "S2 Extra \(UUID().uuidString.prefix(6))", withMessage: true)
        defer {
            ConversationManager.shared.deleteConversation(identifier: emptyConv.id)
            ConversationManager.shared.deleteConversation(identifier: filledConv.id)
            ConversationManager.shared.deleteConversation(identifier: extraConv.id)
        }

        let selectionView = ConversationSelectionView()
        selectionView.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        selectionView.updateDataSource()
        selectionView.layoutIfNeeded()

        let filledPath = try #require(selectionView.dataSource.indexPath(for: filledConv.id))

        // Context menu returns non-nil configuration with stable MenuItemID (never nil).
        let config = try #require(
            selectionView.tableView(selectionView.tableView, contextMenuConfigurationForRowAt: filledPath, point: .zero),
        )
        let itemID = try #require(MenuItemID(identifier: config.identifier))
        #expect(itemID == MenuItemID.conversation(filledConv.id))

        // Refresh freeze while context menu is open, flushing cleanly on contextMenuWillEnd.
        selectionView.tableView(selectionView.tableView, willDisplayContextMenu: config, animator: nil)
        #expect(selectionView.menuHost.isShowingContextMenu == true)

        let addedDuringMenu = makeTestConversation(title: "S2 Added Frozen \(UUID().uuidString.prefix(6))")
        defer { ConversationManager.shared.deleteConversation(identifier: addedDuringMenu.id) }
        selectionView.updateDataSource()
        #expect(selectionView.dataSource.indexPath(for: addedDuringMenu.id) == nil)

        selectionView.tableView(selectionView.tableView, willEndContextMenuInteraction: config, animator: nil)
        #expect(selectionView.menuHost.isShowingContextMenu == false)
        #expect(selectionView.dataSource.indexPath(for: addedDuringMenu.id) != nil)

        // Re-locate rows after the deferred refresh flushed (inserting addedDuringMenu shifts indices).
        let updatedFilledPath = try #require(selectionView.dataSource.indexPath(for: filledConv.id))
        let updatedEmptyPath = try #require(selectionView.dataSource.indexPath(for: emptyConv.id))

        // Trailing swipe on non-empty disables full swipe, has Delete + Duplicate with localized titles & a11y labels.
        let filledTrailing = try #require(
            selectionView.tableView(selectionView.tableView, trailingSwipeActionsConfigurationForRowAt: updatedFilledPath),
        )
        #expect(filledTrailing.performsFirstActionWithFullSwipe == false)
        #expect(filledTrailing.actions.count == 2)
        #expect(filledTrailing.actions.first?.style == .destructive)
        #expect(filledTrailing.actions.allSatisfy { $0.title?.isEmpty == false && $0.accessibilityLabel?.isEmpty == false })

        // Trailing swipe on empty disables full swipe and omits Duplicate (Delete only).
        let emptyTrailing = try #require(
            selectionView.tableView(selectionView.tableView, trailingSwipeActionsConfigurationForRowAt: updatedEmptyPath),
        )
        #expect(emptyTrailing.performsFirstActionWithFullSwipe == false)
        #expect(emptyTrailing.actions.count == 1)
        #expect(emptyTrailing.actions.first?.style == .destructive)

        // Leading swipe on writable conversation provides Favorite with localized title & a11y label.
        let writableLeading = try #require(
            selectionView.tableView(selectionView.tableView, leadingSwipeActionsConfigurationForRowAt: updatedFilledPath),
        )
        #expect(writableLeading.actions.count == 1)
        #expect(writableLeading.actions.first?.title?.isEmpty == false)
        #expect(writableLeading.actions.first?.accessibilityLabel?.isEmpty == false)

        // Leading swipe returns nil and trailing swipe omits Duplicate on 6.0 failed-migration read-only conversations.
        let originalReadOnly = MenuConversationRef.isFailedMigrationReadOnlyCheck
        MenuConversationRef.isFailedMigrationReadOnlyCheck = { $0 == extraConv.id }
        defer { MenuConversationRef.isFailedMigrationReadOnlyCheck = originalReadOnly }

        let extraPath = try #require(selectionView.dataSource.indexPath(for: extraConv.id))
        #expect(selectionView.tableView(selectionView.tableView, leadingSwipeActionsConfigurationForRowAt: extraPath) == nil)
        let readOnlyTrailing = try #require(
            selectionView.tableView(selectionView.tableView, trailingSwipeActionsConfigurationForRowAt: extraPath),
        )
        #expect(readOnlyTrailing.performsFirstActionWithFullSwipe == false)
        #expect(readOnlyTrailing.actions.count == 1)
        #expect(readOnlyTrailing.actions.first?.style == .destructive)

        // VoiceOver custom actions expose localized actions on cells.
        let a11yActions = selectionView.accessibilityCustomActions(for: filledConv.id)
        #expect(!a11yActions.isEmpty)
        #expect(a11yActions.contains { $0.name == String(localized: "Delete Conversation") })
    }

    // MARK: - 2. Multi-Select Mode & Sidebar Batch Toolbar

    @Test
    func multiSelectTogglesRetainsSelectionGatesContextMenuSwipesAndUpdatesSidebarBar() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let convA = makeTestConversation(title: "S2 Multi A \(UUID().uuidString.prefix(6))", withMessage: true)
        let convB = makeTestConversation(title: "S2 Multi B \(UUID().uuidString.prefix(6))", withMessage: false)
        defer {
            ConversationManager.shared.deleteConversation(identifier: convA.id)
            ConversationManager.shared.deleteConversation(identifier: convB.id)
        }

        let sidebar = Sidebar()
        sidebar.frame = CGRect(x: 0, y: 0, width: 320, height: 700)
        let selectionView = sidebar.conversationSelectionView
        selectionView.updateDataSource()
        sidebar.layoutIfNeeded()

        #expect(sidebar.selectButton.accessibilityLabel == String(localized: "Select Conversations"))
        #expect(sidebar.batchActionBar.isHidden == true)

        // Enter multi-select mode.
        selectionView.setSelecting(true, animated: false)
        #expect(selectionView.isSelecting == true)
        #expect(selectionView.tableView.isEditing == true)
        #expect(sidebar.batchActionBar.isHidden == false)
        #expect(sidebar.batchDeleteButton.isEnabled == false)

        let pathA = try #require(selectionView.dataSource.indexPath(for: convA.id))

        // Select row A only.
        selectionView.tableView.selectRow(at: pathA, animated: false, scrollPosition: .none)
        selectionView.tableView(selectionView.tableView, didSelectRowAt: pathA)
        #expect(selectionView.selectedConversationIDs == [convA.id])
        #expect(sidebar.batchDeleteButton.isEnabled == true)
        #expect(sidebar.batchExportButton.isEnabled == true)
        #expect(sidebar.batchFavoriteButton.isEnabled == true)
        #expect(sidebar.selectionCountLabel.text?.contains("1") == true)

        // Retains selection across data source refresh.
        selectionView.updateDataSource()
        #expect(selectionView.selectedConversationIDs == [convA.id])
        let refreshedPathA = try #require(selectionView.dataSource.indexPath(for: convA.id))
        let refreshedPathB = try #require(selectionView.dataSource.indexPath(for: convB.id))

        // Long-pressing selected row returns batch .conversations config; unselected row returns nil.
        let selectedConfig = try #require(
            selectionView.tableView(selectionView.tableView, contextMenuConfigurationForRowAt: refreshedPathA, point: .zero),
        )
        let selectedItemID = try #require(MenuItemID(identifier: selectedConfig.identifier))
        #expect(selectedItemID.kind == "conversations")
        #expect(
            selectionView.tableView(selectionView.tableView, contextMenuConfigurationForRowAt: refreshedPathB, point: .zero) == nil,
        )

        // Swipes return nil while selecting.
        #expect(selectionView.tableView(selectionView.tableView, trailingSwipeActionsConfigurationForRowAt: refreshedPathA) == nil)
        #expect(selectionView.tableView(selectionView.tableView, leadingSwipeActionsConfigurationForRowAt: refreshedPathA) == nil)

        // VoiceOver actions on selected row expose batch actions; unselected row exposes none.
        let batchA11y = selectionView.batchAccessibilityCustomActions()
        #expect(batchA11y.contains { $0.name == String(localized: "Delete Conversations") })
        let cellA = selectionView.tableView.cellForRow(at: refreshedPathA) as? ConversationSelectionView.Cell
        let cellB = selectionView.tableView.cellForRow(at: refreshedPathB) as? ConversationSelectionView.Cell
        if let cellA {
            #expect(cellA.accessibilityCustomActions?.contains { $0.name == String(localized: "Delete Conversations") } == true)
        }
        if let cellB {
            #expect(cellB.accessibilityCustomActions?.isEmpty == true)
        }

        // Batch favorite toggle flips Sidebar batchFavoriteButton from Favorite to Unfavorite after refresh.
        #expect(sidebar.batchFavoriteButton.accessibilityLabel == String(localized: "Favorite"))
        selectionView.performBatchFavoriteToggle()
        selectionView.updateDataSource()
        #expect(sidebar.batchFavoriteButton.accessibilityLabel == String(localized: "Unfavorite"))

        // Select all & deselect all work cleanly.
        selectionView.selectAll()
        #expect(selectionView.selectedConversationIDs.contains(convA.id))
        #expect(selectionView.selectedConversationIDs.contains(convB.id))

        selectionView.deselectAll()
        #expect(selectionView.selectedConversationIDs.isEmpty)
        #expect(sidebar.batchDeleteButton.isEnabled == false)

        // Exit multi-select cleanly.
        selectionView.setSelecting(false, animated: false)
        #expect(selectionView.isSelecting == false)
        #expect(selectionView.tableView.isEditing == false)
    }

    // MARK: - 3. Sidebar Drag & Drop Proposals & Favorite Toggle

    @Test
    func sidebarDragItemsDropDestinationsAndFavoriteToggleSkipReadOnly() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let favConv = makeTestConversation(title: "S2 Fav Anchor \(UUID().uuidString.prefix(6))", withMessage: true, isFavorite: true)
        let writableConv = makeTestConversation(title: "S2 Drag Writable \(UUID().uuidString.prefix(6))", withMessage: true, isFavorite: false)
        let readOnlyConv = makeTestConversation(title: "S2 Drag ReadOnly \(UUID().uuidString.prefix(6))", withMessage: true, isFavorite: false)
        defer {
            ConversationManager.shared.deleteConversation(identifier: favConv.id)
            ConversationManager.shared.deleteConversation(identifier: writableConv.id)
            ConversationManager.shared.deleteConversation(identifier: readOnlyConv.id)
        }

        let selectionView = ConversationSelectionView()
        selectionView.updateDataSource()

        // Drag items carry local conversation tokens without blocking.
        let dragItems = selectionView.menuHost.dragItems(for: [writableConv.id])
        #expect(dragItems.count == 1)
        #expect((dragItems.first?.localObject as? MenuLocalConversationDrag)?.conversationID == writableConv.id)

        // Drop destination resolves Favorite section vs Regular date section vs external new chat.
        let favPath = try #require(selectionView.dataSource.indexPath(for: favConv.id))
        let regPath = try #require(selectionView.dataSource.indexPath(for: writableConv.id))
        #expect(selectionView.dropDestination(for: favPath, payload: .conversations([writableConv.id])) == .sidebarFavoriteSection)
        #expect(selectionView.dropDestination(for: regPath, payload: .conversations([favConv.id])) == .sidebarRegularSection)
        #expect(selectionView.dropDestination(for: nil, payload: .externalText) == .sidebarNewChat)

        // Pure drag-drop proposals match expected UIKit operations.
        let moveProposal = MenuDragDrop.propose(payload: .conversations([writableConv.id]), destination: .sidebarFavoriteSection)
        #expect(MenuHost.tableDropProposal(from: moveProposal).operation == .move)
        let copyProposal = MenuDragDrop.propose(payload: .externalText, destination: .sidebarNewChat)
        #expect(MenuHost.tableDropProposal(from: copyProposal).operation == .copy)

        // Dropping onto Favorite toggles writable conversations and skips failed-migration read-only items.
        let originalReadOnly = MenuConversationRef.isFailedMigrationReadOnlyCheck
        MenuConversationRef.isFailedMigrationReadOnlyCheck = { $0 == readOnlyConv.id }
        defer { MenuConversationRef.isFailedMigrationReadOnlyCheck = originalReadOnly }

        let updatedToFav = MenuHost.applySidebarConversationDrop(ids: [writableConv.id, readOnlyConv.id], toFavorite: true)
        #expect(updatedToFav == 1)
        #expect(ConversationManager.shared.conversation(identifier: writableConv.id)?.isFavorite == true)
        #expect(ConversationManager.shared.conversation(identifier: readOnlyConv.id)?.isFavorite == false)

        // Dropping back onto Date section unfavorites cleanly.
        let updatedToRegular = MenuHost.applySidebarConversationDrop(ids: [writableConv.id], toFavorite: false)
        #expect(updatedToRegular == 1)
        #expect(ConversationManager.shared.conversation(identifier: writableConv.id)?.isFavorite == false)
    }

    // MARK: - 4. ChatView.TitleBar & ChromeControls.NewChatButton

    @Test
    func chatTitleBarAndNewChatButtonAccessibilityLabelsAndUnifiedMenus() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let conv = makeTestConversation(title: "S2 TitleBar \(UUID().uuidString.prefix(6))", withMessage: true)
        defer { ConversationManager.shared.deleteConversation(identifier: conv.id) }

        let titleBar = ChatView.TitleBar()
        titleBar.use(identifier: conv.id)
        #expect(titleBar.menuButton.accessibilityLabel == String(localized: "Conversation Actions"))
        #expect(titleBar.menuButton.menu != nil)

        // Mac Catalyst with collapsed sidebar places Show Sidebar strictly before red Delete Conversation,
        // and flattens the conversation menu with zero "Other" nesting.
        let macPlace = titleBar.currentMenuPlace(isMacCatalystOverride: true, isSidebarCollapsedOverride: true)
        let ref = MenuConversationRef.from(conversation: conv)
        let macPlan = MenuPlanner.plan(
            subject: .conversation(ref),
            place: macPlace,
            surface: .barButton,
            facts: MenuFacts.forConversation(conv),
        )
        #expect(macPlan.maxSubmenuDepth <= 1)
        let macRendered = titleBar.menuHost.makeRenderer(for: .conversation(ref)).menu(for: macPlan, inlineHeader: true)
        let macTitles = collectActionTitles(macRendered)
        let macSubmenus = collectSubmenuTitles(macRendered)
        let showSidebarIdx = try #require(macTitles.firstIndex(of: String(localized: "Show Sidebar")))
        let deleteIdx = try #require(macTitles.firstIndex(of: String(localized: "Delete Conversation")))
        #expect(showSidebarIdx < deleteIdx)
        #expect(!macSubmenus.contains(String(localized: "Other")))

        // NewChatButton: accessibility label, direct tap when templates empty, unified menu when templates present.
        let originalTemplates = ChatTemplateManager.shared.templates
        defer { ChatTemplateManager.shared.replaceTemplates(originalTemplates) }

        ChatTemplateManager.shared.replaceTemplates([:])
        let newChatButton = NewChatButton()
        #expect(newChatButton.accessibilityLabel == String(localized: "New Chat"))
        #expect(newChatButton.showsMenuAsPrimaryAction == false)
        #expect(newChatButton.menu == nil)

        let sampleTemplate = ChatTemplate(name: "S2 Code Reviewer", prompt: "Review code carefully.")
        ChatTemplateManager.shared.replaceTemplates([sampleTemplate.id: sampleTemplate])
        newChatButton.updateMenu()
        #expect(newChatButton.showsMenuAsPrimaryAction == true)
        #expect(newChatButton.menu != nil)
        #expect(ConversationMenuExecutor.scaledTemplateAvatar(for: sampleTemplate.id.uuidString) != nil)
    }

    // MARK: - 5. SearchContentController Context Menu, Safe Preview & VoiceOver

    @Test
    func searchContentControllerProvidesContextMenuSafePreviewAndVoiceOverActions() throws {
        let conv = Conversation(deviceId: Storage.deviceId)
        conv.update(\.objectId, to: "search-s2-conv-1")
        conv.update(\.title, to: "Search Target Chat")
        let sample = ConversationSearchResult(
            conversation: conv,
            matchType: .recent,
            matchedText: "",
            messagePreview: "Preview line",
        )

        let controller = SearchContentController(
            callback: { _ in },
            isFloatingPanel: true,
            recentConversationsProvider: { [sample] },
            searchConversationsProvider: { _ in [sample] },
        )
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 540, height: 472)
        controller.view.layoutIfNeeded()

        let indexPath = IndexPath(row: 0, section: 0)
        let config = try #require(
            controller.tableView(controller.tableView, contextMenuConfigurationForRowAt: indexPath, point: .zero),
        )
        let itemID = try #require(MenuItemID(identifier: config.identifier))
        #expect(itemID == MenuItemID.conversation(conv.id))

        // Detached controller returns nil preview safely (never crashes).
        #expect(
            controller.tableView(controller.tableView, previewForHighlightingContextMenuWithConfiguration: config) == nil,
        )

        // Attached in a live window returns a valid targeted preview.
        try withWindow(size: CGSize(width: 540, height: 472), makeKey: true) { _, rootVC in
            rootVC.addChild(controller)
            controller.view.frame = rootVC.view.bounds
            rootVC.view.addSubview(controller.view)
            controller.didMove(toParent: rootVC)
            controller.view.layoutIfNeeded()
            controller.tableView.reloadData()
            controller.tableView.layoutIfNeeded()

            let preview = controller.tableView(
                controller.tableView,
                previewForHighlightingContextMenuWithConfiguration: config,
            )
            #expect(preview != nil)

            // Context menu lifecycle toggles freeze state cleanly.
            controller.tableView(controller.tableView, willDisplayContextMenu: config, animator: nil)
            #expect(controller.menuHost.isShowingContextMenu == true)
            controller.tableView(controller.tableView, willEndContextMenuInteraction: config, animator: nil)
            #expect(controller.menuHost.isShowingContextMenu == false)

            // SearchResultCell exposes VoiceOver custom actions via MenuHost.
            let cell = controller.tableView(controller.tableView, cellForRowAt: indexPath)
            let actions = cell.accessibilityCustomActions ?? []
            #expect(!actions.isEmpty)
            #expect(actions.contains { $0.name == String(localized: "Delete Conversation") })
        }
    }
}
