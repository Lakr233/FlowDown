@preconcurrency @testable import FlowDown
import Foundation
import Testing

@Suite(.serialized)
struct MenuPlannerOutlineTests {
    private let convID = "11111111-1111-1111-1111-111111111111"
    private let pendingConvID = "fdconv-pending:2026-12/2026-12-19/08-00-00-abcd.fdconv"
    private let legacyUpperConvID = "AA11BB22-CC33-DD44-EE55-FF6677889900"
    private let msgID = "pi-msg-01"
    private let templateID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    private let mcpID = "mcp-server-github"
    private let evalID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!

    // MARK: - Conversations

    @Test
    func emptyConversationDeletesDirectlyWithoutConfirmation() {
        let conv = MenuConversationRef(id: convID, title: "New Chat", creationDateText: "Dec 19", isEmpty: true)
        let plan = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            plan.outline
                == "«New Chat» [Favorite|Rename|Pick New Icon] [Delete Conversation!]",
        )

        // Empty conversation trailing swipe matches context menu: Delete only (no Duplicate, no confirm).
        let trailing = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .trailingSwipe,
            facts: MenuFacts(),
        )
        #expect(trailing.outline == "[Delete Conversation!]")
    }

    @Test
    func pendingPlaceholderAndMixedCaseConversationIDsPlanCleanly() {
        let pendingConv = MenuConversationRef(
            id: pendingConvID,
            title: "Cloud Pending Chat",
            creationDateText: "Dec 19",
            isEmpty: false,
        )
        #expect(pendingConv.id == pendingConvID)
        let pendingPlan = MenuPlanner.plan(
            subject: .conversation(pendingConv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            pendingPlan.outline
                == "«Cloud Pending Chat» [Favorite|Rename|Pick New Icon|Generate New Title] [Save Image >|Export Document >|Compress to New Chat|Generate Chat Template|Duplicate] [Delete Conversation!⚠]",
        )

        let legacyConv = MenuConversationRef(
            id: legacyUpperConvID,
            title: "Legacy Uppercase ID",
            creationDateText: "Dec 18",
            isEmpty: false,
        )
        #expect(legacyConv.id == legacyUpperConvID)
        #expect(legacyConv.id != legacyUpperConvID.lowercased())
    }

    @Test
    func nonEmptyRunningConversationWithCustomIconAndTitleBarVariants() {
        let conv = MenuConversationRef(
            id: convID,
            title: "Architecture Notes",
            creationDateText: "12/19/26, 9:00 AM",
            isFavorite: true,
            hasCustomIcon: true,
            isEmpty: false,
            isRunning: true,
        )
        let facts = MenuFacts(
            modelSupportsTools: false,
            templates: [MenuChoice(id: "tpl-1", title: "Reviewer", symbol: "doc.text")],
        )

        let sidebarPlan = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: facts,
        )
        #expect(
            sidebarPlan.outline
                == "«Architecture Notes» [Terminate] [Unfavorite|Rename|Pick New Icon|Generate New Title⊘] [Save Image >|Export Document >|Compress to New Chat|Generate Chat Template⊘|Duplicate] [Remove Icon!|Delete Conversation!⚠]",
        )

        let iosTitleBar = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .chatTitleBar, isMacCatalyst: false, isSidebarCollapsed: false),
            surface: .barButton,
            facts: facts,
        )
        #expect(
            iosTitleBar.outline
                == "«12/19/26, 9:00 AM» [Terminate] [New Chat|New Chat with Template >] [Unfavorite|Rename|Pick New Icon|Generate New Title⊘] [Save Image >|Export Document >|Compress to New Chat|Generate Chat Template⊘|Duplicate] [Remove Icon!|Delete Conversation!⚠]",
        )
        #expect(iosTitleBar.outline(expandingSubmenus: true).contains("New Chat with Template > ([Reviewer])"))
        #expect(iosTitleBar.outline(expandingSubmenus: true).contains("Export Document > ([Export Markdown|Export Plain Text])"))

        let macCollapsed = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .chatTitleBar, isMacCatalyst: true, isSidebarCollapsed: true),
            surface: .barButton,
            facts: facts,
        )
        #expect(
            macCollapsed.outline
                == "«12/19/26, 9:00 AM» [Terminate] [Show Sidebar] [Unfavorite|Rename|Pick New Icon|Generate New Title⊘] [Save Image >|Export Document >|Compress to New Chat|Generate Chat Template⊘|Duplicate] [Remove Icon!|Delete Conversation!⚠]",
        )

        let searchRow = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .searchResultRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            searchRow.outline
                == "«Architecture Notes» [Terminate] [Unfavorite|Rename|Pick New Icon|Generate New Title] [Save Image >|Export Document >|Compress to New Chat|Generate Chat Template|Duplicate] [Remove Icon!|Delete Conversation!⚠]",
        )
    }

    @Test
    func failedMigrationReadOnlyConversationHidesWriteActions() {
        let conv = MenuConversationRef(
            id: convID,
            title: "Legacy Chat",
            creationDateText: "11/01/25",
            isFavorite: false,
            hasCustomIcon: true,
            isEmpty: false,
            isRunning: true,
            isFailedMigrationReadOnly: true,
        )
        let plan = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            plan.outline
                == "«Legacy Chat» [Save Image >|Export Document >] [Delete Conversation!⚠]",
        )

        let leading = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .leadingSwipe,
            facts: MenuFacts(),
        )
        #expect(leading.isEmpty)

        let trailing = MenuPlanner.plan(
            subject: .conversation(conv),
            place: MenuPlace(screen: .sidebarRow),
            surface: .trailingSwipe,
            facts: MenuFacts(),
        )
        #expect(trailing.outline == "[Delete Conversation!⚠]")
    }

    @Test
    func multiSelectConversationsPlanConfirmsWithCount() {
        let refs = [
            MenuConversationRef(id: convID, title: "A", isFavorite: false, isEmpty: false),
            MenuConversationRef(id: pendingConvID, title: "B", isFavorite: false, isEmpty: false),
        ]
        let plan = MenuPlanner.plan(
            subject: .conversations(refs),
            place: MenuPlace(screen: .sidebarBar, isSelecting: true),
            surface: .barButton,
            facts: MenuFacts(),
        )
        #expect(plan.outline == "[Favorite|Export Markdown] [Delete Conversations!⚠]")
        if case let .item(deleteItem) = plan.sections.last?.first {
            #expect(deleteItem.confirmation?.message.contains("2") == true)
        } else {
            Issue.record("Expected Delete Conversations item in last section")
        }

        // Mixed selection (1 favorited writable + 1 unfavorited read-only) computes favorite state
        // solely from writable items, showing Unfavorite rather than Favorite.
        let mixedFavoritedWritable = [
            MenuConversationRef(id: convID, title: "Fav Writable", isFavorite: true, isEmpty: false),
            MenuConversationRef(id: legacyUpperConvID, title: "Unfav ReadOnly", isFavorite: false, isEmpty: false, isFailedMigrationReadOnly: true),
        ]
        let mixedPlan = MenuPlanner.plan(
            subject: .conversations(mixedFavoritedWritable),
            place: MenuPlace(screen: .sidebarBar, isSelecting: true),
            surface: .barButton,
            facts: MenuFacts(),
        )
        #expect(mixedPlan.outline == "[Unfavorite|Export Markdown] [Delete Conversations!⚠]")

        // All read-only selection hides Favorite/Unfavorite completely while retaining Export and Delete.
        let allReadOnly = [
            MenuConversationRef(id: legacyUpperConvID, title: "ReadOnly", isFavorite: false, isEmpty: false, isFailedMigrationReadOnly: true),
        ]
        let readOnlyPlan = MenuPlanner.plan(
            subject: .conversations(allReadOnly),
            place: MenuPlace(screen: .sidebarBar, isSelecting: true),
            surface: .barButton,
            facts: MenuFacts(),
        )
        #expect(readOnlyPlan.outline == "[Export Markdown] [Delete Conversations!⚠]")
    }

    // MARK: - Messages & Attachments

    @Test
    func userMessageAssistantMessageImageOnlyAndReadOnlyOutlines() {
        let userMessage = MenuMessageRef(
            id: msgID,
            conversationID: convID,
            role: .user,
            hasText: true,
            canRetry: true,
            canRedoEdit: true,
            canRewrite: true,
            canEdit: true,
            canShare: true,
            canCopyAsImage: true,
            followingMessageCount: 3,
        )
        let userPlan = MenuPlanner.plan(
            subject: .message(userMessage),
            place: MenuPlace(screen: .messageRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            userPlan.outline
                == "[Retry|Redo (Edit)] [Copy|View Raw|Copy as Image|Share] [Rewrite >|Edit] [Delete!⚠|Delete w/ After!⚠]",
        )
        if case let .item(deleteAfter) = userPlan.sections.last?.last {
            #expect(deleteAfter.confirmation?.message.contains("4") == true)
        } else {
            Issue.record("Expected Delete w/ After item")
        }

        let assistantText = MenuMessageRef(
            id: msgID,
            conversationID: convID,
            role: .assistant,
            hasText: true,
            hasAttachments: true,
            imageCount: 1,
            canRetry: true,
            canRedoEdit: false,
            canRewrite: true,
            canEdit: true,
            canShare: true,
            canCopyAsImage: true,
            followingMessageCount: 0,
        )
        let assistantPlan = MenuPlanner.plan(
            subject: .message(assistantText),
            place: MenuPlace(screen: .messageRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            assistantPlan.outline
                == "[Retry] [Copy|View Raw|Copy as Image|Share] [Rewrite >|Edit] [Delete!⚠]",
        )
        #expect(
            assistantPlan.outline(expandingSubmenus: true).contains(
                "Rewrite > ([Summarize|Add More Details|Make Professional|Make Friendly|List Key Points|Draw Table])",
            ),
        )

        let imageOnlyAssistant = MenuMessageRef(
            id: msgID,
            conversationID: convID,
            role: .assistant,
            hasText: false,
            hasAttachments: true,
            imageCount: 2,
            canRetry: true,
            canRedoEdit: false,
            canRewrite: true,
            canEdit: true,
            canShare: true,
            canCopyAsImage: true,
            followingMessageCount: 1,
        )
        let imageOnlyPlan = MenuPlanner.plan(
            subject: .message(imageOnlyAssistant),
            place: MenuPlace(screen: .messageRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            imageOnlyPlan.outline
                == "[Retry] [Copy as Image] [Delete!⚠|Delete w/ After!⚠]",
        )

        let readOnlyMessage = MenuMessageRef(
            id: msgID,
            conversationID: convID,
            role: .assistant,
            hasText: true,
            isFailedMigrationReadOnly: true,
            canRetry: true,
            canRedoEdit: true,
            canRewrite: true,
            canEdit: true,
            canShare: true,
            canCopyAsImage: true,
            followingMessageCount: 5,
        )
        let readOnlyPlan = MenuPlanner.plan(
            subject: .message(readOnlyMessage),
            place: MenuPlace(screen: .messageRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(readOnlyPlan.outline == "[Copy|View Raw|Copy as Image|Share]")
        let readOnlyActions = readOnlyPlan.sections.flatMap { $0 }.compactMap { node -> MenuActionID? in
            if case let .item(item) = node { return item.action }
            if case let .submenu(sub) = node { return sub.action }
            return nil
        }
        let forbiddenWriteActions: Set<MenuActionID> = [
            .retryMessage, .redoEditMessage, .rewriteMessage, .editMessage, .deleteMessage, .deleteMessageAndAfter,
        ]
        #expect(Set(readOnlyActions).isDisjoint(with: forbiddenWriteActions))

        // Hint messages produce an empty plan (both writable and read-only).
        let hintMessage = MenuMessageRef(
            id: "hint-short-id",
            conversationID: pendingConvID,
            role: .hint,
            hasText: true,
        )
        let hintPlan = MenuPlanner.plan(
            subject: .message(hintMessage),
            place: MenuPlace(screen: .messageRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(hintPlan.isEmpty)

        // Error messages remain gated by their capability flags.
        let errorMessage = MenuMessageRef(
            id: "err-short-id",
            conversationID: convID,
            role: .error,
            hasText: true,
            canRetry: false,
            canRedoEdit: false,
            canRewrite: false,
            canEdit: false,
            canShare: true,
            canCopyAsImage: true,
            followingMessageCount: 0,
        )
        let errorPlan = MenuPlanner.plan(
            subject: .message(errorMessage),
            place: MenuPlace(screen: .messageRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(errorPlan.outline == "[Copy|View Raw|Copy as Image|Share] [Delete!⚠]")
    }

    @Test
    func toolAttachmentsAndAttachmentTileOutlines() {
        let singleTool = MenuPlanner.plan(
            subject: .toolAttachments(messageID: msgID, conversationID: convID, imageCount: 1),
            place: MenuPlace(screen: .toolAttachmentsRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(singleTool.outline == "[Copy as Image|Share]")

        let multiTool = MenuPlanner.plan(
            subject: .toolAttachments(messageID: msgID, conversationID: convID, imageCount: 3),
            place: MenuPlace(screen: .toolAttachmentsRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(multiTool.outline == "[Copy as Image|Save All Images|Share]")

        let imageTile = MenuAttachmentRef(
            id: "a1",
            messageID: msgID,
            conversationID: convID,
            kind: .image,
            fileName: "diagram.png",
        )
        let normalTilePlan = MenuPlanner.plan(
            subject: .messageAttachment(imageTile),
            place: MenuPlace(screen: .messageAttachmentTile),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(normalTilePlan.outline == "«diagram.png» [Quick Look|Copy Image|Share|Add to Input]")

        var readOnlyTile = imageTile
        readOnlyTile.isFailedMigrationReadOnly = true
        let readOnlyTilePlan = MenuPlanner.plan(
            subject: .messageAttachment(readOnlyTile),
            place: MenuPlace(screen: .messageAttachmentTile),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(readOnlyTilePlan.outline == "«diagram.png» [Quick Look|Copy Image|Share]")

        let webTraceSource = MenuTraceSourceRef(
            id: "https://example.com/article",
            host: "example.com",
            urlString: "https://example.com/article",
            opensInBrowser: true,
        )
        let webTracePlan = MenuPlanner.plan(
            subject: .traceSearchSource(webTraceSource),
            place: MenuPlace(screen: .traceSearchRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(webTracePlan.outline == "«example.com» [View|Share|Open in Default Browser]")

        let nonWebTraceSource = MenuTraceSourceRef(
            id: "flowdown://chat/123",
            host: "chat",
            urlString: "flowdown://chat/123",
            opensInBrowser: false,
        )
        let nonWebTracePlan = MenuPlanner.plan(
            subject: .traceSearchSource(nonWebTraceSource),
            place: MenuPlace(screen: .traceSearchRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(nonWebTracePlan.outline == "«chat» [Share]")

        let hostlessTraceSource = MenuTraceSourceRef(
            id: "mailto:test@example.com",
            host: "",
            urlString: "mailto:test@example.com",
            opensInBrowser: false,
        )
        let hostlessTracePlan = MenuPlanner.plan(
            subject: .traceSearchSource(hostlessTraceSource),
            place: MenuPlace(screen: .traceSearchRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(hostlessTracePlan.header == nil)
        #expect(hostlessTracePlan.outline == "[Share]")
    }

    // MARK: - Settings, Evaluations & Logs

    @Test
    func cloudAndLocalModelOutlines() {
        let localModel = MenuModelRef(
            id: "local-1",
            displayName: "Qwen 2.5",
            isLocal: true,
            modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit",
            canDuplicate: false,
        )
        let localPlan = MenuPlanner.plan(
            subject: .model(localModel),
            place: MenuPlace(screen: .modelListRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            localPlan.outline
                == "«Qwen 2.5» [New Chat with Model] [Verify Model|Evaluate] [Open in Hugging Face|Export Model] [Delete Model!⚠]",
        )

        let cloudModel = MenuModelRef(
            id: "cloud-1",
            displayName: "GPT-4.1",
            isLocal: false,
            modelIdentifier: "gpt-4.1",
            canDuplicate: true,
        )
        let cloudPlan = MenuPlanner.plan(
            subject: .model(cloudModel),
            place: MenuPlace(screen: .modelEditorBar),
            surface: .barButton,
            facts: MenuFacts(),
        )
        #expect(
            cloudPlan.outline
                == "[New Chat with Model] [Verify Model|Evaluate] [Export Model|Duplicate] [Delete Model!⚠]",
        )

        let swipePlan = MenuPlanner.plan(
            subject: .model(cloudModel),
            place: MenuPlace(screen: .modelListRow),
            surface: .trailingSwipe,
            facts: MenuFacts(),
        )
        #expect(swipePlan.outline == "[Delete Model!⚠]")
    }

    @Test
    func templateMCPServerEvaluationAndLogOutlines() {
        let templatePlan = MenuPlanner.plan(
            subject: .chatTemplate(MenuChatTemplateRef(id: templateID, name: "Code Review")),
            place: MenuPlace(screen: .chatTemplateListRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            templatePlan.outline
                == "«Code Review» [New Chat with Template] [Edit|Duplicate|Export Template] [Delete Template!⚠]",
        )

        let mcpLoggedOut = MenuPlanner.plan(
            subject: .mcpServer(MenuMCPServerRef(id: mcpID, displayName: "GitHub", isEnabled: true, requiresLogin: true, isLoggedIn: false)),
            place: MenuPlace(screen: .mcpToolsRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            mcpLoggedOut.outline
                == "«GitHub» [Sign In|Disable|Verify Configuration] [Export Server] [Delete Server!⚠]",
        )

        let mcpLoggedInDisabled = MenuPlanner.plan(
            subject: .mcpServer(MenuMCPServerRef(id: mcpID, displayName: "Linear", isEnabled: false, requiresLogin: true, isLoggedIn: true)),
            place: MenuPlace(screen: .mcpToolsRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(
            mcpLoggedInDisabled.outline
                == "«Linear» [Sign Out|Enable|Verify Configuration] [Export Server] [Delete Server!⚠]",
        )

        let evalSessionPlan = MenuPlanner.plan(
            subject: .evaluationSession(MenuEvaluationSessionRef(id: evalID, title: "Nightly Run")),
            place: MenuPlace(screen: .evaluationHistoryRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(evalSessionPlan.outline == "«Nightly Run» [Open|Export Evaluation] [Delete Evaluation!⚠]")

        let evalCasePassPlan = MenuPlanner.plan(
            subject: .evaluationCase(MenuEvaluationCaseRef(id: "case-1", sessionID: evalID, title: "Math Prompt", outcome: .pass, canRerun: true)),
            place: MenuPlace(screen: .evaluationCaseCard),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(evalCasePassPlan.outline == "«Math Prompt» [Mark as Failure] [Re-run] [Delete Case!⚠]")

        let evalCaseFailPlan = MenuPlanner.plan(
            subject: .evaluationCase(MenuEvaluationCaseRef(id: "case-2", sessionID: evalID, title: "Logic Prompt", outcome: .fail, canRerun: true)),
            place: MenuPlace(screen: .evaluationCaseCard),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(evalCaseFailPlan.outline == "«Logic Prompt» [Mark as Success] [Re-run] [Delete Case!⚠]")

        let evalCasePendingPlan = MenuPlanner.plan(
            subject: .evaluationCase(MenuEvaluationCaseRef(id: "case-3", sessionID: evalID, title: "Open Prompt", outcome: .pending, canRerun: true)),
            place: MenuPlace(screen: .evaluationCaseDetailBar),
            surface: .barButton,
            facts: MenuFacts(),
        )
        #expect(evalCasePendingPlan.outline == "[Mark as Success|Mark as Failure] [Re-run] [Delete Case!⚠]")

        let logEntryPlan = MenuPlanner.plan(
            subject: .logEntry(MenuLogEntryRef(id: "log-1", timestampText: "2026-12-19T09:15:00Z", hasBody: true)),
            place: MenuPlace(screen: .logViewerRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(logEntryPlan.outline == "«2026-12-19T09:15:00Z» [Copy Line|Copy Message]")

        let logViewerPending = MenuPlanner.plan(
            subject: .page(.logViewer),
            place: MenuPlace(screen: .logViewerBar),
            surface: .barButton,
            facts: MenuFacts(
                loaded: MenuFactKind.immediateDefaults,
                logFilterChoices: [
                    MenuChoice(id: "debug", title: "Debug", isSelected: true),
                    MenuChoice(id: "error", title: "Error", isSelected: false, isDisabled: true),
                ],
                hasLogs: true,
            ),
        )
        #expect(
            logViewerPending.outline(expandingSubmenus: true)
                == "[Filter by Level > ([Debug✓|Error⊘])|Filter by Category ⏳] [Refresh|Share] [Clear Logs!⚠]",
        )

        let logViewerLoadedEmptyCategories = MenuPlanner.plan(
            subject: .page(.logViewer),
            place: MenuPlace(screen: .logViewerBar),
            surface: .barButton,
            facts: MenuFacts(
                loaded: Set(MenuFactKind.allCases),
                logFilterChoices: [MenuChoice(id: "info", title: "Info", isSelected: true)],
                logCategoryChoices: [],
                hasLogs: false,
            ),
        )
        #expect(
            logViewerLoadedEmptyCategories.outline(expandingSubmenus: true)
                == "[Filter by Level > ([Info✓])|Filter by Category > ([No categories⊘])] [Refresh|Share⊘] [Clear Logs!⚠⊘]",
        )
    }
}
