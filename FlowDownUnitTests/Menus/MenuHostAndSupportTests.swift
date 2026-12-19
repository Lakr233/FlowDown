import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct MenuHostAndSupportTests {
    // MARK: - MenuRenderer

    @Test
    func rendererUsesDeferredFactoryDisablesDestructiveFullSwipeAndProtectsVoiceOver() {
        var deferredCalls = 0
        var performed: [MenuActionID] = []

        let renderer = MenuRenderer(
            deferredFactory: { provider in
                deferredCalls += 1
                return MenuRenderer.uncached(provider)
            },
            perform: { item in
                performed.append(item.action)
            },
            resolvePending: { _ in [] },
        )

        // Pending node invokes deferredFactory.
        let pendingPlan = MenuPlan(sections: [[.pending(.filterLogCategory, title: "Filter by Category")]])
        let menu = renderer.menu(for: pendingPlan)
        #expect(deferredCalls == 1)
        #expect(!menu.children.isEmpty)

        // Destructive trailing swipe disables full swipe and puts Delete on outer trailing edge.
        let conv = MenuConversationRef(id: "conv-notes-1", title: "Notes", isEmpty: false)
        let trailingPlan = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .trailingSwipe,
            facts: MenuFacts(),
        )
        let trailingConfig = renderer.swipeConfiguration(for: trailingPlan, edge: .trailingSwipe)
        #expect(trailingConfig != nil)
        #expect(trailingConfig?.performsFirstActionWithFullSwipe == false)
        #expect(trailingConfig?.actions.count == 2)
        #expect(trailingConfig?.actions.first?.style == .destructive)
        #expect(trailingConfig?.actions.first?.title?.isEmpty == false)
        #expect(trailingConfig?.actions.first?.accessibilityLabel?.isEmpty == false)
        #expect(trailingConfig?.actions.last?.style == .normal)
        #expect(trailingConfig?.actions.last?.title?.isEmpty == false)
        #expect(trailingConfig?.actions.last?.accessibilityLabel?.isEmpty == false)

        // Non-destructive leading swipe allows full swipe and provides localized title + a11y label.
        let leadingPlan = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .leadingSwipe,
            facts: MenuFacts(),
        )
        let leadingConfig = renderer.swipeConfiguration(for: leadingPlan, edge: .leadingSwipe)
        #expect(leadingConfig?.performsFirstActionWithFullSwipe == true)
        #expect(leadingConfig?.actions.count == 1)
        #expect(leadingConfig?.actions.first?.title?.isEmpty == false)
        #expect(leadingConfig?.actions.first?.accessibilityLabel?.isEmpty == false)

        // VoiceOver runnableAlone runs single item or firstPickIsDefault == true submenu,
        // and NEVER auto-picks a firstPickIsDefault == false picker submenu.
        let pickerSubmenu = MenuPlanSubmenu(
            action: .newChatWithTemplate,
            title: "New Chat with Template",
            symbol: "doc.badge.plus",
            sections: [[
                MenuPlanItem(action: .newChatWithTemplate, payloadID: "tpl-a", title: "Template A", symbol: "doc.text"),
                MenuPlanItem(action: .newChatWithTemplate, payloadID: "tpl-b", title: "Template B", symbol: "doc.text"),
            ]],
            firstPickIsDefault: false,
        )
        #expect(renderer.runnableAlone(.submenu(pickerSubmenu)) == nil)
        #expect(renderer.runResolvedForVoiceOver([.submenu(pickerSubmenu)]) == false)
        #expect(performed.isEmpty)

        let defaultSubmenu = MenuPlanSubmenu(
            action: .exportConversationDocument,
            title: "Export Document",
            symbol: "square.and.arrow.up",
            sections: [[
                MenuPlanItem(action: .exportConversationMarkdown, title: "Export Markdown", symbol: "doc.richtext"),
            ]],
            firstPickIsDefault: true,
        )
        #expect(renderer.runnableAlone(.submenu(defaultSubmenu))?.action == .exportConversationMarkdown)
        #expect(renderer.runResolvedForVoiceOver([.submenu(defaultSubmenu)]) == true)
        #expect(performed == [.exportConversationMarkdown])

        let enabledItem = MenuPlanItem(action: .copyMessage, title: "Copy", symbol: "doc.on.doc")
        let disabledItem = MenuPlanItem(action: .editMessage, title: "Edit", symbol: "pencil", isDisabled: true)
        let headerPlan = MenuPlan(header: "Conversation", sections: [[.item(enabledItem)]])
        let contextRendered = renderer.menu(for: headerPlan)
        #expect(contextRendered.title == "Conversation")
        #expect((contextRendered.children.first as? UIMenu)?.title == "")
        let buttonRendered = renderer.menu(for: headerPlan, inlineHeader: true)
        #expect(buttonRendered.title == "")
        #expect((buttonRendered.children.first as? UIMenu)?.title == "Conversation")

        // Inline header survives when a leading section renders zero elements (e.g. pending section with no resolver).
        let rendererWithoutResolver = MenuRenderer(perform: { _ in }, resolvePending: nil)
        let leadingEmptyPlan = MenuPlan(
            header: "Leading Empty Header",
            sections: [
                [.pending(.filterLogCategory, title: "Filter by Category")],
                [.item(enabledItem)],
            ],
        )
        let leadingEmptyRendered = rendererWithoutResolver.menu(for: leadingEmptyPlan, inlineHeader: true)
        #expect(leadingEmptyRendered.title == "")
        #expect(leadingEmptyRendered.children.count == 1)
        #expect((leadingEmptyRendered.children.first as? UIMenu)?.title == "Leading Empty Header")

        let a11yPlan = MenuPlan(sections: [[.item(enabledItem), .item(disabledItem), .submenu(pickerSubmenu)]])
        let a11yActions = renderer.accessibilityActions(for: a11yPlan)
        #expect(a11yActions.map(\.name) == [
            "Copy",
            "New Chat with Template: Template A",
            "New Chat with Template: Template B",
        ])

        let excludedActions = renderer.accessibilityActions(for: a11yPlan, excludingPrimary: .copyMessage)
        #expect(excludedActions.map(\.name) == [
            "New Chat with Template: Template A",
            "New Chat with Template: Template B",
        ])
    }

    // MARK: - MenuHost & MenuItemID & MenuPreview

    @Test
    func menuHostFreezesAndFlushesCallbacksInFIFOAndUsesStableIdentifiers() {
        let host = MenuHost(place: MenuPlace(screen: .sidebarRow))
        var events: [String] = []

        // Immediate execution when no menu is open.
        host.afterContextMenuCloses { events.append("immediate") }
        #expect(events == ["immediate"])

        let pendingRawID = "fdconv-pending:2026-12/2026-12-19/08-00-00-abcd.fdconv"
        let id = MenuItemID.conversation(pendingRawID)
        let roundTripped = MenuItemID(identifier: id.nsStringIdentifier)
        #expect(roundTripped == id)
        #expect(roundTripped?.kind == "conversation")
        #expect(roundTripped?.payload == pendingRawID)
        #expect(MenuItemID(identifier: nil) == nil)
        #expect(MenuItemID(identifier: "   " as NSString) == nil)

        // Exact casing and non-UUID message / MCP IDs round-trip verbatim without UUID normalization.
        let upperConvID = MenuItemID.conversation("Legacy-Conv-UPPER")
        let lowerConvID = MenuItemID.conversation("legacy-conv-upper")
        #expect(upperConvID != lowerConvID)
        #expect(MenuItemID(identifier: upperConvID.nsStringIdentifier)?.payload == "Legacy-Conv-UPPER")

        let shortMsgID = MenuItemID.message("pi-m1")
        #expect(MenuItemID(identifier: shortMsgID.nsStringIdentifier)?.kind == "message")
        #expect(MenuItemID(identifier: shortMsgID.nsStringIdentifier)?.payload == "pi-m1")

        let mcpItemID = MenuItemID.mcpServer("mcp:server/Prod-1")
        #expect(MenuItemID(identifier: mcpItemID.nsStringIdentifier)?.kind == "mcpServer")
        #expect(MenuItemID(identifier: mcpItemID.nsStringIdentifier)?.payload == "mcp:server/Prod-1")

        // Multi-select conversation IDs escape commas so distinct sets never collide.
        #expect(MenuItemID.conversations(["a,b", "c"]) != MenuItemID.conversations(["a", "b,c"]))

        host.contextMenuWillDisplay(identifier: id)
        #expect(host.isShowingContextMenu == true)
        #expect(host.openContextMenuID == id)

        host.afterContextMenuCloses { events.append("first") }
        host.afterContextMenuCloses { events.append("second") }
        host.afterContextMenuCloses { events.append("third") }
        #expect(events == ["immediate"])

        host.contextMenuWillEnd()
        #expect(host.isShowingContextMenu == false)
        #expect(host.openContextMenuID == nil)
        #expect(events == ["immediate", "first", "second", "third"])

        // Valid subject returns non-nil configuration and evaluates facts() exactly once.
        let subject = MenuSubject.conversation(MenuConversationRef(id: pendingRawID, title: "Hello"))
        var factsEvaluationCount = 0
        let config = host.contextMenuConfiguration(for: subject, id: id, facts: {
            factsEvaluationCount += 1
            return MenuFacts()
        })
        #expect(config != nil)
        #expect(factsEvaluationCount == 1)
        #expect(MenuItemID(identifier: config?.identifier) == id)

        // Empty plans (such as .hint messages) return nil so UIKit never performs a menuless empty lift.
        let hintSubject = MenuSubject.message(MenuMessageRef(id: "hint-1", conversationID: pendingRawID, role: .hint))
        var hintFactsCount = 0
        let hintConfig = host.contextMenuConfiguration(for: hintSubject, id: MenuItemID.message("hint-1"), facts: {
            hintFactsCount += 1
            return MenuFacts()
        })
        #expect(hintConfig == nil)
        #expect(hintFactsCount == 1)
    }

    @Test
    func detachedPresentOnTopAndMenuPreviewFailSafely() {
        let detachedVC = UIViewController()
        #expect(detachedVC.topPresentableController == nil)
        #expect(detachedVC.presentOnTop(UIViewController(), animated: false) == false)

        let detachedView = UIView(frame: CGRect(x: 0, y: 0, width: 120, height: 44))
        #expect(MenuPreview.targetedPreview(for: detachedView) == nil)
        #expect(MenuPreview.targetedPreview(for: nil) == nil)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        rootVC.view.addSubview(detachedView)

        #expect(rootVC.topPresentableController === rootVC)
        let preview = MenuPreview.targetedPreview(for: detachedView, cornerRadius: 12)
        #expect(preview != nil)
        #expect(preview?.parameters.visiblePath != nil)

        let dragParams = MenuPreview.dragParameters(for: detachedView, cornerRadius: 12)
        #expect(dragParams.visiblePath != nil)
    }

    // MARK: - MenuDragDrop & MenuSerialImportQueue

    @Test
    func dragDropProposalMatrixAndSerialImportQueue() async {
        let convID = "fdconv-pending:2026-12/2026-12-19/08-00-00-abcd.fdconv"
        let msgID = "pi-msg-01"

        #expect(
            MenuDragDrop.propose(payload: .conversations([convID]), destination: .sidebarFavoriteSection)
                == MenuDropProposal(operation: .move),
        )
        #expect(
            MenuDragDrop.propose(payload: .messageImage(messageID: msgID, attachmentID: "img-1"), destination: .chatInput(isReadOnly: false))
                == MenuDropProposal(operation: .copy, serializesImports: false),
        )
        #expect(
            MenuDragDrop.propose(payload: .messageImage(messageID: msgID, attachmentID: "img-1"), destination: .chatInput(isReadOnly: true))
                == MenuDropProposal(operation: .forbidden),
        )
        #expect(
            MenuDragDrop.propose(payload: .externalFiles(count: 2), destination: .chatInput(isReadOnly: false))
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .externalFolder, destination: .chatInput(isReadOnly: false))
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .modelFile, destination: .modelList)
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .templateReorder(UUID()), destination: .chatTemplateList(isLocalReorder: true))
                == MenuDropProposal(operation: .move),
        )
        #expect(
            MenuDragDrop.propose(payload: .templateFile, destination: .chatTemplateList(isLocalReorder: false))
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .mcpServerFile, destination: .mcpServerList)
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .evaluationManifestFile, destination: .evaluationAssistant)
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .evaluationReportFile, destination: .evaluationHistory)
                == MenuDropProposal(operation: .copy, serializesImports: true),
        )
        #expect(
            MenuDragDrop.propose(payload: .unsupported, destination: .chatInput(isReadOnly: false))
                == MenuDropProposal(operation: .cancel),
        )

        // Serial import queue executes 3 concurrently submitted jobs strictly in FIFO order without overlap.
        let queue = MenuSerialImportQueue()
        var trace: [String] = []
        var activeCount = 0
        var maxConcurrent = 0

        for index in 1 ... 3 {
            queue.enqueue {
                activeCount += 1
                maxConcurrent = max(maxConcurrent, activeCount)
                trace.append("start-\(index)")
                await Task.yield()
                try? await Task.sleep(nanoseconds: 5_000_000)
                trace.append("end-\(index)")
                activeCount -= 1
            }
        }

        await queue.waitUntilIdle()
        #expect(maxConcurrent == 1)
        #expect(activeCount == 0)
        #expect(queue.isProcessing == false)
        #expect(trace == ["start-1", "end-1", "start-2", "end-2", "start-3", "end-3"])
    }

    // MARK: - MenuCommands & UIBarButtonItem+Duo

    @Test
    func menuCommandsOrderingYieldRulesAndRebuildObserver() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 10))!
        let day2Morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 9))!
        let day2Evening = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21))!
        let day3 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 8))!

        let pendingID = "fdconv-pending:2026-12/2026-12-19/08-00-00-abcd.fdconv"
        let legacyUpperID = "LEGACY-CONV-UPPER"
        let entries = [
            MenuCommands.SidebarConversationEntry(id: legacyUpperID, isFavorite: false, creation: day1),
            MenuCommands.SidebarConversationEntry(id: "fav-older", isFavorite: true, creation: day1),
            MenuCommands.SidebarConversationEntry(id: "day2-a", isFavorite: false, creation: day2Morning),
            MenuCommands.SidebarConversationEntry(id: pendingID, isFavorite: false, creation: day3),
            MenuCommands.SidebarConversationEntry(id: "fav-newer", isFavorite: true, creation: day3),
            MenuCommands.SidebarConversationEntry(id: "day2-b", isFavorite: false, creation: day2Evening),
        ]
        let ordered = MenuCommands.sidebarOrderedIdentifiers(entries, calendar: calendar)
        #expect(ordered == ["fav-older", "fav-newer", pendingID, "day2-a", "day2-b", legacyUpperID])

        // Bare key yields during text editing; Command-modified shortcut stays active unless modal is presented.
        let bareSpace = MenuShortcut(input: " ", modifiers: [])
        #expect(MenuCommands.shouldYieldShortcut(bareSpace, isEditingText: false, hasModalPresentation: false) == false)
        #expect(MenuCommands.shouldYieldShortcut(bareSpace, isEditingText: true, hasModalPresentation: false) == true)
        #expect(MenuCommands.shouldYieldShortcut(bareSpace, isEditingText: false, hasModalPresentation: true) == true)

        let cmdN = MenuShortcut(input: "n", modifiers: [.command])
        #expect(MenuCommands.shouldYieldShortcut(cmdN, isEditingText: true, hasModalPresentation: false) == false)
        #expect(MenuCommands.shouldYieldShortcut(cmdN, isEditingText: false, hasModalPresentation: true) == true)

        // All command specs come from MenuCatalogue.
        #expect(MenuCommands.spec(for: .newChat)?.shortcut.input == "n")
        #expect(MenuCommands.spec(for: .deleteConversation)?.isDestructive == true)

        // Rebuild observer fires on template catalog updates and stops after invalidate().
        let subject = PassthroughSubject<Void, Never>()
        var rebuildCount = 0
        let observer = MenuCommandsRebuildObserver(publisher: subject) {
            rebuildCount += 1
        }
        subject.send(())
        subject.send(())
        #expect(rebuildCount == 2)

        observer.invalidate()
        subject.send(())
        #expect(rebuildCount == 2)
    }

    @Test
    func duoBarButtonItemGuaranteesNonEmptyTitleAndAccessibilityLabel() {
        let highItem = UIBarButtonItem.duoItem(
            title: "Actions",
            symbol: "ellipsis",
            accessibilityLabel: "Conversation Actions",
            priority: .high,
        )
        #expect(highItem.title == "Actions")
        #expect(highItem.accessibilityLabel == "Conversation Actions")
        #expect(highItem.image != nil)

        let fallbackItem = UIBarButtonItem.duoItem(
            title: "   ",
            symbol: "plus",
            accessibilityLabel: "",
            priority: .low,
        )
        #expect(fallbackItem.title?.isEmpty == false)
        #expect(fallbackItem.accessibilityLabel?.isEmpty == false)

        let standardItem = UIBarButtonItem.duoItem(title: "Done", priority: .standard)
            .keepsOutOfOverflow()
            .yieldsToOverflow()
        #expect(standardItem.title == "Done")
        #expect(standardItem.accessibilityLabel == "Done")
    }
}
