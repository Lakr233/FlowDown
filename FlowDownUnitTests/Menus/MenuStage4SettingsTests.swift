@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct MenuStage4SettingsTests {
    // MARK: - Helpers

    /// Computes maximum non-inline submenu nesting depth inside a list of `UIMenuElement` values.
    /// Inline menus (`.displayInline`) do not add a submenu level; non-inline menus add 1 level.
    private func maxNonInlineSubmenuDepth(in elements: [UIMenuElement]) -> Int {
        var deepest = 0
        for element in elements {
            guard let menu = element as? UIMenu else { continue }
            let isInline = menu.options.contains(.displayInline)
            let childDepth = maxNonInlineSubmenuDepth(in: menu.children)
            let depth = (isInline ? 0 : 1) + childDepth
            if depth > deepest {
                deepest = depth
            }
        }
        return deepest
    }

    private func hasNestedInlineMenu(in elements: [UIMenuElement], insideInline: Bool = false) -> Bool {
        for element in elements {
            guard let menu = element as? UIMenu else { continue }
            let isInline = menu.options.contains(.displayInline)
            if isInline, insideInline {
                return true
            }
            if hasNestedInlineMenu(in: menu.children, insideInline: insideInline || isInline) {
                return true
            }
        }
        return false
    }

    private func collectActions(in elements: [UIMenuElement]) -> [UIAction] {
        elements.flatMap { element -> [UIAction] in
            if let action = element as? UIAction {
                return [action]
            }
            if let menu = element as? UIMenu {
                return collectActions(in: menu.children)
            }
            return []
        }
    }

    // MARK: - 1. Hugging Face Model URL Single Source of Truth

    @Test
    func huggingFaceModelURL_usesFullModelIdentifierAndMatchesAcrossListAndEditor() throws {
        let valid = try #require(MenuURLs.huggingFaceModelURL(modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit"))
        #expect(valid.absoluteString == "https://huggingface.co/mlx-community/Qwen2.5-7B-Instruct-4bit")
        #expect(valid.absoluteString != "https://huggingface.co/mlx-community")

        let trimmed = try #require(MenuURLs.huggingFaceModelURL(modelIdentifier: " /org/model-v2/ "))
        #expect(trimmed.absoluteString == "https://huggingface.co/org/model-v2")

        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "   ") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "../escape") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "org//model") == nil)

        // Both list and editor share ModelMenuExecutor.subject & MenuPlanner.planModel.
        let ref = MenuModelRef(
            id: "local-hf-1",
            displayName: "Qwen2.5-7B",
            isLocal: true,
            modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit",
        )
        let listPlan = MenuPlanner.plan(subject: .model(ref), place: MenuPlace(screen: .modelListRow), surface: .contextMenu, facts: MenuFacts())
        let editorPlan = MenuPlanner.plan(subject: .model(ref), place: MenuPlace(screen: .modelEditorBar), surface: .barButton, facts: MenuFacts())
        let listActions = listPlan.sections.flatMap { $0 }.compactMap { node -> MenuActionID? in
            if case let .item(item) = node { return item.action }
            return nil
        }
        let editorActions = editorPlan.sections.flatMap { $0 }.compactMap { node -> MenuActionID? in
            if case let .item(item) = node { return item.action }
            return nil
        }
        #expect(listActions == editorActions)
        #expect(listActions.contains(.openModelOnHuggingFace))
        #expect(listPlan.header == "Qwen2.5-7B")
        #expect(editorPlan.header == nil)

        // Delete confirmation personalizes with the model's display name.
        if case let .item(deleteItem) = listPlan.sections.last?.last {
            #expect(deleteItem.isDestructive && deleteItem.confirms)
            #expect(deleteItem.confirmation?.message.contains("Qwen2.5-7B") == true)
        } else {
            Issue.record("Expected destructive Delete Model item in final section")
        }
    }

    // MARK: - 2. CloudModelEditor Body Fields Flattening

    @Test
    func bodyFieldsMenu_hasMaxSubmenuDepthOneAndDestructiveClearLast() throws {
        let empty = CloudModelEditorController.buildBodyFieldsMenuElements(dictionary: [:], apply: { _ in })
        #expect(maxNonInlineSubmenuDepth(in: empty) == 1)
        #expect(try empty.map { try #require($0 as? UIMenu) }.map(\.title) == [
            String(localized: "Reasoning"),
            String(localized: "Sampling"),
            String(localized: "Provider"),
            String(localized: "Modalities"),
        ])

        let configured = CloudModelEditorController.buildBodyFieldsMenuElements(
            dictionary: [
                "reasoning": ["effort": "high"],
                "temperature": 0.75,
                "provider": ["zdr": true],
                "modalities": ["text"],
            ],
            apply: { _ in },
        )
        #expect(maxNonInlineSubmenuDepth(in: configured) == 1)

        let reasoningMenu = try #require(configured.first as? UIMenu)
        let lastReasoningSection = try #require(reasoningMenu.children.last as? UIMenu)
        let clearAction = try #require(lastReasoningSection.children.last as? UIAction)
        #expect(clearAction.title == String(localized: "Clear Reasoning"))
        #expect(clearAction.attributes.contains(.destructive))

        let samplingMenu = try #require(configured[1] as? UIMenu)
        let advancedSection = try #require(samplingMenu.children.last as? UIMenu)
        #expect(advancedSection.options.contains(.displayInline))
        #expect(advancedSection.title == String(localized: "Advanced"))
    }

    // MARK: - 3. CloudModelEditor Select from Server Flattening

    @Test
    func selectFromServerMenu_respectsMaxDepthOneWithoutNetworkCalls() throws {
        let editor = CloudModelEditorController(identifier: "stage4-server-menu-test")

        let loading = editor.buildServerSelectionElement(state: .loading) { _ in }
        #expect(maxNonInlineSubmenuDepth(in: [loading]) == 1)

        let empty = editor.buildServerSelectionElement(state: .loaded([])) { _ in }
        #expect(maxNonInlineSubmenuDepth(in: [empty]) == 1)

        // <= 12 models across multiple scopes -> single 1-level "Select from Server" submenu with inline scopes.
        let smallMultiScope = [
            "openai/gpt-4.1",
            "openai/gpt-4.1-mini",
            "anthropic/claude-sonnet",
            "deepseek/deepseek-chat",
        ]
        let smallElement = try #require(editor.buildServerSelectionElement(
            state: .loaded(smallMultiScope),
            selectedModelID: "anthropic/claude-sonnet",
        ) { _ in } as? UIMenu)
        #expect(!smallElement.options.contains(.displayInline))
        #expect(maxNonInlineSubmenuDepth(in: [smallElement]) == 1)
        let smallActions = collectActions(in: [smallElement])
        #expect(smallActions.first { $0.title == "claude-sonnet" }?.state == .on)
        #expect(smallActions.first { $0.title == "gpt-4.1" }?.state == .off)

        // > 12 models within a single scope -> single 1-level "Select from Server" submenu.
        let largeSingleScope = (1 ... 15).map { "openai/model-\($0)" }
        let singleScopeElement = try #require(editor.buildServerSelectionElement(
            state: .loaded(largeSingleScope),
            selectedModelID: "openai/model-3",
        ) { _ in } as? UIMenu)
        #expect(!singleScopeElement.options.contains(.displayInline))
        #expect(maxNonInlineSubmenuDepth(in: [singleScopeElement]) == 1)

        // > 12 models across multiple scopes -> top-level inline "Select from Server" with 1-level scope submenus.
        let largeMultiScope = (1 ... 8).map { "openai/gpt-\($0)" } + (1 ... 8).map { "anthropic/claude-\($0)" }
        let largeElement = try #require(editor.buildServerSelectionElement(
            state: .loaded(largeMultiScope),
            selectedModelID: "openai/gpt-2",
        ) { _ in } as? UIMenu)
        #expect(largeElement.options.contains(.displayInline))
        #expect(maxNonInlineSubmenuDepth(in: [largeElement]) == 1)
        let largeActions = collectActions(in: [largeElement])
        #expect(largeActions.first { $0.title == "gpt-2" }?.state == .on)
        #expect(largeActions.first { $0.title == "claude-1" }?.state == .off)
    }

    // MARK: - 4. Context Length & Application Prompt Behavior Live Checkmarks

    @Test
    func contextLengthAndApplicationPromptBehaviorMenus_useUncachedLiveCheckmarks() throws {
        let page = SettingPageController(title: "Test")
        page.loadViewIfNeeded()

        var currentLength: ModelContextLength? = ModelContextLength.allCases.first
        let row = page.addContextLengthRow(current: { currentLength }) { newValue in
            currentLength = newValue
        }
        let initialMenu = try #require(row.valueLabel.menu)
        #expect(initialMenu.children.first is UIDeferredMenuElement)
        #expect(row.valueLabel.showsMenuAsPrimaryAction)

        // ChatTemplateEditorController application prompt behavior menu reflects live state.
        var tpl = ChatTemplate()
        tpl.name = "Stage4 Behavior Test"
        tpl.inheritApplicationPrompt = true
        ChatTemplateManager.shared.addTemplate(tpl)
        defer { ChatTemplateManager.shared.remove(for: tpl.id) }

        let editor = ChatTemplateEditorController(templateIdentifier: tpl.id)
        editor.loadViewIfNeeded()

        let behaviorRow = try #require(editor.applicationPromptBehaviorRow)
        let behaviorMenu = try #require(behaviorRow.valueLabel.menu)
        #expect(behaviorMenu.children.first is UIDeferredMenuElement)

        let beforeActions = editor.buildApplicationPromptBehaviorActions(updating: behaviorRow)
        #expect(beforeActions.count == 2)
        #expect(beforeActions[0].state == .on && beforeActions[1].state == .off)

        editor.template.inheritApplicationPrompt = false
        let afterActions = editor.buildApplicationPromptBehaviorActions(updating: behaviorRow)
        #expect(afterActions[0].state == .off && afterActions[1].state == .on)
        #expect(behaviorRow.valueLabel.menu === behaviorMenu)
    }

    // MARK: - 5. ChatTemplateListController Add Menu, Context Menu & Trailing Swipe

    @Test
    func chatTemplateListController_addMenuFlatAndRowMenusAligned() throws {
        var tpl = ChatTemplate()
        tpl.name = "Stage4 Review Template"
        tpl.prompt = "Be thorough and concise."
        ChatTemplateManager.shared.addTemplate(tpl)
        defer { ChatTemplateManager.shared.remove(for: tpl.id) }

        let controller = ChatTemplateListController()
        controller.loadViewIfNeeded()
        controller.reload(items: [tpl.id], animated: false)

        // Add menu has zero nested inlineMenu.
        let addItems = controller.createAddTemplateMenuItems()
        #expect(addItems.count == 2)
        #expect(!hasNestedInlineMenu(in: addItems))
        let addBarButton = try #require(controller.navigationItem.rightBarButtonItem)
        let addMenu = try #require(addBarButton.menu)
        #expect(addMenu.children.first is UIDeferredMenuElement)

        // Row context menu has non-nil MenuItemID and all 5 actions via MenuPlanner.
        let indexPath = IndexPath(row: 0, section: 0)
        let contextConfig = try #require(controller.tableView(controller.tableView, contextMenuConfigurationForRowAt: indexPath, point: .zero))
        let itemID = try #require(MenuItemID(identifier: contextConfig.identifier))
        #expect(itemID == .chatTemplate(tpl.id))

        let subject = try #require(ChatTemplateMenuExecutor.subject(for: tpl.id))
        let plan = MenuPlanner.plan(subject: subject, place: MenuPlace(screen: .chatTemplateListRow), surface: .contextMenu, facts: MenuFacts())
        #expect(plan.outline == "«Stage4 Review Template» [New Chat with Template] [Edit|Duplicate|Export Template] [Delete Template!⚠]")

        // Trailing swipe disables full swipe and confirms; leading swipe is nil.
        let trailing = try #require(controller.tableView(controller.tableView, trailingSwipeActionsConfigurationForRowAt: indexPath))
        #expect(!trailing.performsFirstActionWithFullSwipe)
        #expect(trailing.actions.count == 1 && trailing.actions.first?.style == .destructive)
        #expect(controller.tableView(controller.tableView, leadingSwipeActionsConfigurationForRowAt: indexPath) == nil)
    }

    // MARK: - 6. ToolsController & MCPEditorController Alignment

    @Test
    func toolsAndMCPEditor_haveAddTitleVerifyActionAndConfirmedDelete() throws {
        let tools = SettingController.SettingContent.ToolsController()
        tools.loadViewIfNeeded()
        let addBarItem = try #require(tools.navigationItem.rightBarButtonItem)
        #expect(addBarItem.title == String(localized: "Add MCP Server"))
        #expect(addBarItem.accessibilityLabel == String(localized: "Add MCP Server"))
        let toolsAddMenu = try #require(addBarItem.menu)
        #expect(toolsAddMenu.children.first is UIDeferredMenuElement)

        let created = MCPService.shared.create()
        MCPService.shared.edit(identifier: created.id) { server in
            server.update(\.name, to: "Stage4 Test Server")
            server.update(\.endpoint, to: "https://mcp.example.com/mcp/")
        }
        defer { MCPService.shared.remove(created.id) }

        tools.applyMCPServers([created.id])
        let row0 = IndexPath(row: 0, section: 0)
        let contextConfig = try #require(tools.tableView(tools.mcpTableView, contextMenuConfigurationForRowAt: row0, point: .zero))
        #expect(MenuItemID(identifier: contextConfig.identifier) == .mcpServer(created.id))

        let subject = try #require(MCPServerMenuExecutor.subject(for: created.id))
        let plan = MenuPlanner.plan(subject: subject, place: MenuPlace(screen: .mcpToolsRow), surface: .contextMenu, facts: MenuFacts())
        #expect(plan.header == "Stage4 Test Server")
        #expect(plan.outline.contains("Verify Configuration"))
        #expect(plan.outline.contains("Export Server"))
        #expect(plan.outline.contains("Delete Server!⚠"))

        let editor = MCPEditorController(clientId: created.id)
        editor.loadViewIfNeeded()
        let editorElements = editor.makeMoreActionsMenuElements()
        #expect(maxNonInlineSubmenuDepth(in: editorElements) <= 1)
        let editorActions = collectActions(in: editorElements)
        #expect(editorActions.contains { $0.title == String(localized: "Verify Configuration") })
        #expect(editorActions.contains { $0.title == String(localized: "Export Server") })
        let lastSection = try #require(editorElements.last as? UIMenu)
        let deleteAction = try #require(lastSection.children.last as? UIAction)
        #expect(deleteAction.title == String(localized: "Delete Server"))
        #expect(deleteAction.attributes.contains(.destructive))
    }

    // MARK: - 7. LogViewerController Uncached Menu & Live Checkmarks

    @Test
    func logViewerController_keepsUncachedMenuIdentityAndStandardStates() throws {
        let viewer = LogViewerController()
        viewer.loadViewIfNeeded()

        let barItem = try #require(viewer.navigationItem.rightBarButtonItem)
        let initialMenu = try #require(barItem.menu)
        #expect(initialMenu.children.first is UIDeferredMenuElement)

        // Reloading must NEVER reassign rightBarButtonItem.menu.
        viewer.reloadLogs()
        #expect(barItem.menu === initialMenu)

        // Empty logs disable Share, Clear Logs, and show disabled "No categories".
        let emptyFacts = LogMenuExecutor.factsForLogViewer(
            selectedLevels: [.info, .error],
            selectedCategories: [],
            allCategories: [],
            hasLogs: false,
        )
        let emptyPlan = MenuPlanner.plan(subject: .page(.logViewer), place: MenuPlace(screen: .logViewerBar), surface: .barButton, facts: emptyFacts)
        let renderedEmpty = MenuRenderer(perform: { _ in }).menu(for: emptyPlan, inlineHeader: true)
        let emptyActions = collectActions(in: renderedEmpty.children)

        // Level filter uses standard UIAction.state (.on/.off), never checkmark image.
        let infoAction = try #require(emptyActions.first { $0.title == LogLevel.info.rawValue })
        let debugAction = try #require(emptyActions.first { $0.title == LogLevel.debug.rawValue })
        #expect(infoAction.state == .on && infoAction.image == nil)
        #expect(debugAction.state == .off && debugAction.image == nil)

        let noCategoriesAction = try #require(emptyActions.first { $0.title == String(localized: "No categories") })
        #expect(noCategoriesAction.attributes.contains(.disabled))

        let shareAction = try #require(emptyActions.first { $0.title == String(localized: "Share") })
        let clearAction = try #require(emptyActions.first { $0.title == String(localized: "Clear Logs") })
        #expect(shareAction.attributes.contains(.disabled))
        #expect(clearAction.attributes.contains(.disabled))
        #expect(clearAction.attributes.contains(.destructive))

        // Non-empty logs enable Share & Clear Logs and mark "All Categories" as .on.
        let populatedFacts = LogMenuExecutor.factsForLogViewer(
            selectedLevels: [.debug, .info, .error],
            selectedCategories: [],
            allCategories: ["Network", "UI"],
            hasLogs: true,
        )
        let populatedPlan = MenuPlanner.plan(subject: .page(.logViewer), place: MenuPlace(screen: .logViewerBar), surface: .barButton, facts: populatedFacts)
        let renderedPopulated = MenuRenderer(perform: { _ in }).menu(for: populatedPlan, inlineHeader: true)
        let populatedActions = collectActions(in: renderedPopulated.children)
        let allCatAction = try #require(populatedActions.first { $0.title == String(localized: "All Categories") })
        #expect(allCatAction.state == .on && allCatAction.image == nil)
        #expect(populatedActions.first { $0.title == String(localized: "Share") }?.attributes.contains(.disabled) == false)
        #expect(populatedActions.first { $0.title == String(localized: "Clear Logs") }?.attributes.contains(.disabled) == false)
    }

    // MARK: - 8. PermissionController LAN Single-Tap Open Settings Fix

    @Test
    func permissionController_lanUnableToDetermineOpensSettingsDirectlyWithoutMenuDance() {
        let controller = SettingController.SettingContent.PermissionController()
        controller.loadViewIfNeeded()

        var openSettingsCount = 0
        controller.handleLANPermissionCheck(on: controller.lanUsage, hostName: "localhost") {
            openSettingsCount += 1
        }

        #expect(controller.lanUsage.value == String(localized: "Unable to Determine"))
        #expect(controller.lanUsage.valueLabel.menu == nil)
        #expect(!controller.lanUsage.valueLabel.showsMenuAsPrimaryAction)

        // The very next tap opens Settings immediately (no 3-tap dance!).
        controller.lanUsage.valueLabel.sendActions(for: .touchUpInside)
        #expect(openSettingsCount == 1)
    }

    // MARK: - 9. Evaluation Suite Planner, Executor, History Menus & Drop Proposals

    @Test
    func evaluationSuite_caseOutcomesHistoryMenusAndDropProposals() throws {
        let evalCase = EvaluationManifest.Suite.Case(
            title: "Stage4 Eval Case",
            content: [.init(type: .request, textRepresentation: "2 + 2 = ?")],
            verifier: [.contains(pattern: "4")],
        )
        let suite = EvaluationManifest.Suite(title: "Math", description: "", cases: [evalCase])
        let manifest = EvaluationManifest(title: "Stage4 Suite", description: "", suites: [suite])
        let session = EvaluationSession(options: EvaluationOptions(modelIdentifier: "test-model", manifesets: [manifest]))
        let liveCase = try #require(session.allCases.first)

        // Pending (.notDetermined, .processing, .awaitingJudging) shows both Mark as Success & Mark as Failure.
        #expect(EvaluationMenuExecutor.outcomeState(for: nil) == .pending)
        #expect(EvaluationMenuExecutor.outcomeState(for: .notDetermined) == .pending)
        #expect(EvaluationMenuExecutor.outcomeState(for: .processing) == .pending)
        #expect(EvaluationMenuExecutor.outcomeState(for: .awaitingJudging) == .pending)

        let pendingPlan = MenuPlanner.plan(
            subject: EvaluationMenuExecutor.caseSubject(for: liveCase, in: session),
            place: MenuPlace(screen: .evaluationCaseCard),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(pendingPlan.outline == "«Stage4 Eval Case» [Mark as Success|Mark as Failure] [Re-run] [Delete Case!⚠]")

        // Marking success switches plan to show Mark as Failure.
        EvaluationMenuExecutor.updateCaseOutcome(session: session, caseItem: liveCase, outcome: .pass)
        let passPlan = MenuPlanner.plan(
            subject: EvaluationMenuExecutor.caseSubject(for: liveCase, in: session),
            place: MenuPlace(screen: .evaluationCaseCard),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(passPlan.outline == "«Stage4 Eval Case» [Mark as Failure] [Re-run] [Delete Case!⚠]")

        // Marking failure switches plan to show Mark as Success.
        EvaluationMenuExecutor.updateCaseOutcome(session: session, caseItem: liveCase, outcome: .fail)
        let failPlan = MenuPlanner.plan(
            subject: EvaluationMenuExecutor.caseSubject(for: liveCase, in: session),
            place: MenuPlace(screen: .evaluationCaseDetailBar),
            surface: .barButton,
            facts: MenuFacts(),
        )
        #expect(failPlan.outline == "[Mark as Success] [Re-run] [Delete Case!⚠]")

        // EvaluationCaseDetailController bar button uses uncached deferred menu.
        let detail = EvaluationCaseDetailController(caseItem: liveCase, session: session)
        detail.loadViewIfNeeded()
        let detailMenu = try #require(detail.navigationItem.rightBarButtonItem?.menu)
        #expect(detailMenu.children.first is UIDeferredMenuElement)

        // EvaluationHistoryController context menu, trailing swipe, and drag-out.
        let history = EvaluationHistoryController()
        history.loadViewIfNeeded()
        history.sessions = [session]
        history.applySnapshot(animated: false)
        let row0 = IndexPath(row: 0, section: 0)
        let historyContext = try #require(history.tableView(history.tableView, contextMenuConfigurationForRowAt: row0, point: .zero))
        #expect(MenuItemID(identifier: historyContext.identifier) == .evaluationSession(session.id))
        let historySwipe = try #require(history.tableView(history.tableView, trailingSwipeActionsConfigurationForRowAt: row0))
        #expect(!historySwipe.performsFirstActionWithFullSwipe)
        #expect(historySwipe.actions.count == 1 && historySwipe.actions.first?.style == .destructive)
        #expect(history.tableView(history.tableView, leadingSwipeActionsConfigurationForRowAt: row0) == nil)

        // Delete case removes it from the session.
        EvaluationMenuExecutor.deleteCase(liveCase, in: session)
        #expect(session.allCases.isEmpty)
        try? EvaluationSessionManager.shared.delete(id: session.id)

        // Drop proposals for .fdmodel, .fdem, .fder, .fdmcp, .fdtemplate.
        #expect(MenuDragDrop.propose(payload: .modelFile, destination: .modelList) == MenuDropProposal(operation: .copy, serializesImports: true))
        #expect(MenuDragDrop.propose(payload: .unsupported, destination: .modelList) == MenuDropProposal(operation: .cancel))
        #expect(MenuDragDrop.propose(payload: .evaluationManifestFile, destination: .evaluationAssistant) == MenuDropProposal(operation: .copy, serializesImports: true))
        #expect(MenuDragDrop.propose(payload: .evaluationReportFile, destination: .evaluationHistory) == MenuDropProposal(operation: .copy, serializesImports: true))
        #expect(MenuDragDrop.propose(payload: .mcpServerFile, destination: .mcpServerList) == MenuDropProposal(operation: .copy, serializesImports: true))
        #expect(MenuDragDrop.propose(payload: .templateReorder(UUID()), destination: .chatTemplateList(isLocalReorder: true)) == MenuDropProposal(operation: .move))
        #expect(MenuDragDrop.propose(payload: .templateFile, destination: .chatTemplateList(isLocalReorder: false)) == MenuDropProposal(operation: .copy, serializesImports: true))
    }

    // MARK: - 10. TranslationProviderViewController Deferred Uncached Menus

    @Test
    func translationProviderViewController_preservesDeferredMenuIdentityAndLiveCheckmarks() throws {
        let suiteName = "wiki.qaq.fd.stage4.tp.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let modelA = TranslationModelOption.cloud(CloudModel(deviceId: "test", objectId: "m-a", model_identifier: "gpt-a", name: "Alpha"))
        let modelB = TranslationModelOption.cloud(CloudModel(deviceId: "test", objectId: "m-b", model_identifier: "gpt-b", name: "Beta"))

        let vc = TranslationProviderViewController(inputText: "", availableModels: [modelA, modelB], defaults: defaults)
        vc.loadViewIfNeeded()

        let modelMenu = try #require(vc.modelMenuButton.menu)
        let languageMenu = try #require(vc.languageMenuButton.menu)
        #expect(modelMenu.children.first is UIDeferredMenuElement)
        #expect(languageMenu.children.first is UIDeferredMenuElement)

        vc.selectModel(modelB)
        #expect(vc.modelMenuButton.menu === modelMenu)
        let modelActions = vc.buildModelMenuActions()
        #expect(modelActions.first { $0.title == "Alpha" }?.state == .off)
        #expect(modelActions.first { $0.title == "Beta" }?.state == .on)

        let french = try #require(CommonTranslationLanguage.allCases.first { $0.rawValue == "Français" })
        vc.selectLanguage(french)
        #expect(vc.languageMenuButton.menu === languageMenu)
        let langActions = vc.buildLanguageMenuActions()
        #expect(langActions.first { $0.title == french.title }?.state == .on)
    }
}
