import Foundation

enum MenuPlanner {
    static func plan(
        subject: MenuSubject,
        place: MenuPlace,
        surface: MenuSurface,
        facts: MenuFacts,
    ) -> MenuPlan {
        switch subject {
        case let .conversation(ref):
            return planConversation(ref, place: place, surface: surface, facts: facts)
        case let .conversations(refs):
            return planConversations(refs, facts: facts)
        case let .message(ref):
            return planMessage(ref, facts: facts)
        case let .messageAttachment(ref):
            return planMessageAttachment(ref, facts: facts)
        case let .toolAttachments(_, _, imageCount):
            return planToolAttachments(imageCount: imageCount)
        case let .traceSearchSource(ref):
            return planTraceSearchSource(ref)
        case let .model(ref):
            return planModel(ref, place: place, surface: surface)
        case let .chatTemplate(ref):
            return planChatTemplate(ref, place: place, surface: surface)
        case let .mcpServer(ref):
            return planMCPServer(ref, place: place, surface: surface)
        case let .evaluationSession(ref):
            return planEvaluationSession(ref, place: place, surface: surface)
        case let .evaluationCase(ref):
            return planEvaluationCase(ref, place: place)
        case let .logEntry(ref):
            return planLogEntry(ref)
        case let .page(page):
            return planPage(page, place: place, facts: facts)
        }
    }

    // MARK: - Conversation

    private static func planConversation(
        _ ref: MenuConversationRef,
        place: MenuPlace,
        surface: MenuSurface,
        facts: MenuFacts,
    ) -> MenuPlan {
        let readOnly = ref.isFailedMigrationReadOnly || facts.isFailedMigrationReadOnly
        let deleteConfirmation: MenuConfirmation? = if ref.isEmpty {
            nil
        } else {
            MenuConfirmation(
                title: String(localized: "Delete Conversation"),
                message: ref.title.isEmpty
                    ? String(localized: "Are you sure you want to delete this conversation? This action cannot be undone.")
                    : String(localized: "Are you sure you want to delete \"\(ref.title)\"? This action cannot be undone."),
                confirmTitle: String(localized: "Delete"),
                cancelTitle: String(localized: "Cancel"),
                isDestructive: true,
            )
        }
        let deleteItem = MenuLayout.item(
            .deleteConversation,
            confirmsOverride: !ref.isEmpty,
            confirmationOverride: deleteConfirmation,
        )

        if surface == .leadingSwipe {
            guard !readOnly else { return MenuPlan(sections: []) }
            let action: MenuActionID = ref.isFavorite ? .unfavoriteConversation : .favoriteConversation
            return MenuPlan(sections: [[.item(MenuLayout.item(action))]])
        }

        if surface == .trailingSwipe {
            // Keep destructive actions in the final section to preserve the universal MenuPlan invariant;
            // MenuRenderer places the destructive action on the outer trailing edge and disables full swipe.
            var sections: [[MenuPlanNode]] = []
            if !readOnly, !ref.isEmpty {
                sections.append([.item(MenuLayout.item(.duplicateConversation))])
            }
            sections.append([.item(deleteItem)])
            return MenuPlan(sections: sections)
        }

        let header: String? = switch place.screen {
        case .chatTitleBar:
            ref.creationDateText.isEmpty ? nil : ref.creationDateText
        default:
            ref.title.isEmpty ? nil : ref.title
        }

        var sections: [[MenuPlanNode]] = []

        // Group 1: Running state control (non-destructive so destructive group stays strictly last).
        if ref.isRunning, !readOnly {
            sections.append([.item(MenuLayout.item(.terminateConversation))])
        }

        // Group 2: Chat title bar creation shortcuts (iOS / iPadOS).
        if place.screen == .chatTitleBar, !place.isMacCatalyst {
            let templateItems = MenuLayout.choiceItems(
                action: .newChatWithTemplate,
                choices: facts.templates,
                emptyPlaceholderTitle: String(localized: "No Chat Templates"),
            )
            sections.append([
                .item(MenuLayout.item(.newChat)),
                .submenu(MenuLayout.submenu(.newChatWithTemplate, sections: [templateItems], firstPickIsDefault: false)),
            ])
        }

        // Group 3: Mac Catalyst collapsed sidebar toggle (strictly before destructive group).
        if place.screen == .chatTitleBar, place.isMacCatalyst, place.isSidebarCollapsed {
            sections.append([.item(MenuLayout.item(.showSidebar))])
        }

        // Group 4: Editing and organization (hidden for 6.0 failed-migration read-only conversations).
        if !readOnly {
            var group4: [MenuPlanNode] = [
                .item(MenuLayout.item(ref.isFavorite ? .unfavoriteConversation : .favoriteConversation)),
                .item(MenuLayout.item(.renameConversation)),
                .item(MenuLayout.item(.pickConversationIcon)),
            ]
            if !ref.isEmpty {
                group4.append(.item(MenuLayout.item(.generateConversationTitle, isDisabled: !facts.modelSupportsTools)))
            }
            sections.append(group4)
        }

        // Group 5: Sharing and derived actions for non-empty conversations.
        if !ref.isEmpty {
            var group5: [MenuPlanNode] = []
            let presetItems = MenuLayout.choiceItems(
                action: .saveConversationImage,
                choices: facts.capturePresets,
            )
            if !presetItems.isEmpty {
                group5.append(.submenu(MenuLayout.submenu(.saveConversationImage, sections: [presetItems], firstPickIsDefault: false)))
            }
            let exportItems = [
                MenuLayout.item(.exportConversationMarkdown),
                MenuLayout.item(.exportConversationPlainText),
            ]
            group5.append(.submenu(MenuLayout.submenu(.exportConversationDocument, sections: [exportItems], firstPickIsDefault: false)))
            if !readOnly {
                group5.append(.item(MenuLayout.item(.compressConversation)))
                group5.append(.item(MenuLayout.item(.generateChatTemplate, isDisabled: !facts.modelSupportsTools)))
                group5.append(.item(MenuLayout.item(.duplicateConversation)))
            }
            sections.append(group5)
        }

        // Group 6: Destructive actions strictly last.
        var destructiveGroup: [MenuPlanNode] = []
        if ref.hasCustomIcon, !readOnly {
            destructiveGroup.append(.item(MenuLayout.item(.removeConversationIcon, confirmsOverride: false)))
        }
        destructiveGroup.append(.item(deleteItem))
        sections.append(destructiveGroup)

        return MenuPlan(header: header, sections: sections)
    }

    private static func planConversations(
        _ refs: [MenuConversationRef],
        facts: MenuFacts,
    ) -> MenuPlan {
        guard !refs.isEmpty else { return MenuPlan(sections: []) }
        let writable = refs.filter { !$0.isFailedMigrationReadOnly && !facts.isFailedMigrationReadOnly }
        let allFavorited = facts.isAllFavorited || (!writable.isEmpty && writable.allSatisfy(\.isFavorite))
        var group1: [MenuPlanNode] = []
        if !writable.isEmpty {
            group1.append(.item(MenuLayout.item(allFavorited ? .unfavoriteConversation : .favoriteConversation)))
        }
        if refs.contains(where: { !$0.isEmpty }) {
            group1.append(.item(MenuLayout.item(.exportConversationMarkdown)))
        }

        let count = refs.count
        let title = count == 1
            ? String(localized: "Delete Conversation")
            : String(localized: "Delete \(count) Conversations")
        let message = count == 1
            ? String(localized: "Are you sure you want to delete this conversation? This action cannot be undone.")
            : String(localized: "Are you sure you want to delete \(count) conversations? This action cannot be undone.")
        let confirmation = MenuConfirmation(
            title: title,
            message: message,
            confirmTitle: String(localized: "Delete"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        let destructiveGroup: [MenuPlanNode] = [
            .item(MenuLayout.item(.deleteConversations, confirmsOverride: true, confirmationOverride: confirmation)),
        ]

        return MenuPlan(sections: [group1, destructiveGroup])
    }

    // MARK: - Message & Attachments

    private static func planMessage(
        _ ref: MenuMessageRef,
        facts: MenuFacts,
    ) -> MenuPlan {
        guard ref.role != .hint else { return MenuPlan(sections: []) }
        let readOnly = ref.isFailedMigrationReadOnly || facts.isFailedMigrationReadOnly
        let isImageOnlyAssistant = ref.role == .assistant && !ref.hasText && ref.hasAttachments

        if readOnly {
            var readGroup: [MenuPlanNode] = []
            if isImageOnlyAssistant {
                if ref.canCopyAsImage {
                    readGroup.append(.item(MenuLayout.item(.copyAsImage)))
                }
            } else {
                if ref.hasText {
                    readGroup.append(.item(MenuLayout.item(.copyMessage)))
                    readGroup.append(.item(MenuLayout.item(.viewRawMessage)))
                }
                if ref.canCopyAsImage {
                    readGroup.append(.item(MenuLayout.item(.copyAsImage)))
                }
                if ref.canShare {
                    readGroup.append(.item(MenuLayout.item(.shareMessage)))
                }
            }
            return MenuPlan(sections: [readGroup])
        }

        var sections: [[MenuPlanNode]] = []

        if isImageOnlyAssistant {
            var group1: [MenuPlanNode] = []
            if ref.canRetry {
                group1.append(.item(MenuLayout.item(.retryMessage)))
            }
            sections.append(group1)

            var group2: [MenuPlanNode] = []
            if ref.canCopyAsImage {
                group2.append(.item(MenuLayout.item(.copyAsImage)))
            }
            sections.append(group2)
        } else {
            var group1: [MenuPlanNode] = []
            if ref.canRetry {
                group1.append(.item(MenuLayout.item(.retryMessage)))
            }
            if ref.role == .user, ref.canRedoEdit {
                group1.append(.item(MenuLayout.item(.redoEditMessage)))
            }
            sections.append(group1)

            var group2: [MenuPlanNode] = []
            if ref.hasText {
                group2.append(.item(MenuLayout.item(.copyMessage)))
                group2.append(.item(MenuLayout.item(.viewRawMessage)))
            }
            if ref.canCopyAsImage {
                group2.append(.item(MenuLayout.item(.copyAsImage)))
            }
            if ref.canShare {
                group2.append(.item(MenuLayout.item(.shareMessage)))
            }
            sections.append(group2)

            var group3: [MenuPlanNode] = []
            if ref.hasText, ref.canRewrite, !facts.rewriteChoices.isEmpty {
                let rewriteItems = MenuLayout.choiceItems(
                    action: .rewriteMessage,
                    choices: facts.rewriteChoices,
                )
                group3.append(.submenu(MenuLayout.submenu(.rewriteMessage, sections: [rewriteItems], firstPickIsDefault: false)))
            }
            if ref.hasText, ref.canEdit {
                group3.append(.item(MenuLayout.item(.editMessage)))
            }
            sections.append(group3)
        }

        // Group 4: Destructive actions strictly last and confirmed.
        var group4: [MenuPlanNode] = [
            .item(MenuLayout.item(.deleteMessage)),
        ]
        if ref.followingMessageCount > 0 {
            let affectedCount = 1 + ref.followingMessageCount
            let confirmation = MenuConfirmation(
                title: String(localized: "Delete w/ After"),
                message: String(localized: "Are you sure you want to delete \(affectedCount) messages? This action cannot be undone."),
                confirmTitle: String(localized: "Delete"),
                cancelTitle: String(localized: "Cancel"),
                isDestructive: true,
            )
            group4.append(.item(MenuLayout.item(.deleteMessageAndAfter, confirmsOverride: true, confirmationOverride: confirmation)))
        }
        sections.append(group4)

        return MenuPlan(sections: sections)
    }

    private static func planToolAttachments(imageCount: Int) -> MenuPlan {
        var group1: [MenuPlanNode] = [
            .item(MenuLayout.item(.copyAsImage)),
        ]
        if imageCount > 1 {
            group1.append(.item(MenuLayout.item(.saveAllImages)))
        }
        group1.append(.item(MenuLayout.item(.shareAttachment)))
        return MenuPlan(sections: [group1])
    }

    private static func planMessageAttachment(_ ref: MenuAttachmentRef, facts: MenuFacts) -> MenuPlan {
        let readOnly = ref.isFailedMigrationReadOnly || facts.isFailedMigrationReadOnly
        var group1: [MenuPlanNode] = [
            .item(MenuLayout.item(.quickLookAttachment)),
        ]
        if ref.kind == .image {
            group1.append(.item(MenuLayout.item(.copyAttachmentImage)))
        }
        group1.append(.item(MenuLayout.item(.shareAttachment)))
        if !readOnly {
            group1.append(.item(MenuLayout.item(.addAttachmentToInput)))
        }
        return MenuPlan(header: ref.fileName, sections: [group1])
    }

    private static func planTraceSearchSource(_ ref: MenuTraceSourceRef) -> MenuPlan {
        let header = ref.host.isEmpty ? nil : ref.host
        guard ref.opensInBrowser else {
            return MenuPlan(header: header, sections: [[.item(MenuLayout.item(.shareTraceSource))]])
        }
        let group: [MenuPlanNode] = [
            .item(MenuLayout.item(.viewTraceSource)),
            .item(MenuLayout.item(.shareTraceSource)),
            .item(MenuLayout.item(.openTraceSourceInBrowser)),
        ]
        return MenuPlan(header: header, sections: [group])
    }

    // MARK: - Model

    private static func planModel(
        _ ref: MenuModelRef,
        place: MenuPlace,
        surface: MenuSurface,
    ) -> MenuPlan {
        let deleteConfirmation = MenuConfirmation(
            title: String(localized: "Delete Model"),
            message: ref.displayName.isEmpty
                ? String(localized: "Are you sure you want to delete this model? This action cannot be undone.")
                : String(localized: "Are you sure you want to delete \"\(ref.displayName)\"? This action cannot be undone."),
            confirmTitle: String(localized: "Delete"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        let deleteItem = MenuLayout.item(.deleteModel, confirmationOverride: deleteConfirmation)

        if surface == .leadingSwipe {
            return MenuPlan(sections: [])
        }
        if surface == .trailingSwipe {
            return MenuPlan(sections: [[.item(deleteItem)]])
        }

        let header = place.screen == .modelListRow ? ref.displayName : nil
        let group1: [MenuPlanNode] = [.item(MenuLayout.item(.newChatWithModel))]
        let group2: [MenuPlanNode] = [
            .item(MenuLayout.item(.validateModel)),
            .item(MenuLayout.item(.evaluateModel)),
        ]
        var group3: [MenuPlanNode] = []
        if ref.isLocal {
            group3.append(.item(MenuLayout.item(.openModelOnHuggingFace)))
        }
        group3.append(.item(MenuLayout.item(.exportModel)))
        if !ref.isLocal, ref.canDuplicate {
            group3.append(.item(MenuLayout.item(.duplicateModel)))
        }
        let group4: [MenuPlanNode] = [.item(deleteItem)]
        return MenuPlan(header: header, sections: [group1, group2, group3, group4])
    }

    // MARK: - Chat Template

    private static func planChatTemplate(
        _ ref: MenuChatTemplateRef,
        place: MenuPlace,
        surface: MenuSurface,
    ) -> MenuPlan {
        let deleteConfirmation = MenuConfirmation(
            title: String(localized: "Delete Template"),
            message: ref.name.isEmpty
                ? String(localized: "Are you sure you want to delete this template? This action cannot be undone.")
                : String(localized: "Are you sure you want to delete \"\(ref.name)\"? This action cannot be undone."),
            confirmTitle: String(localized: "Delete"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        let deleteItem = MenuLayout.item(.deleteChatTemplate, confirmationOverride: deleteConfirmation)

        if surface == .leadingSwipe {
            return MenuPlan(sections: [])
        }
        if surface == .trailingSwipe {
            return MenuPlan(sections: [[.item(deleteItem)]])
        }

        let header = place.screen == .chatTemplateListRow ? ref.name : nil
        let group1: [MenuPlanNode] = [.item(MenuLayout.item(.newChatWithTemplate, payloadID: ref.id.uuidString))]
        var group2: [MenuPlanNode] = []
        if place.screen != .chatTemplateEditorBar {
            group2.append(.item(MenuLayout.item(.editChatTemplate)))
        }
        group2.append(.item(MenuLayout.item(.duplicateChatTemplate)))
        group2.append(.item(MenuLayout.item(.exportChatTemplate)))
        let group3: [MenuPlanNode] = [.item(deleteItem)]
        return MenuPlan(header: header, sections: [group1, group2, group3])
    }

    // MARK: - MCP Server

    private static func planMCPServer(
        _ ref: MenuMCPServerRef,
        place: MenuPlace,
        surface: MenuSurface,
    ) -> MenuPlan {
        let deleteConfirmation = MenuConfirmation(
            title: String(localized: "Delete Server"),
            message: ref.displayName.isEmpty
                ? String(localized: "Are you sure you want to delete this MCP server? This action cannot be undone.")
                : String(localized: "Are you sure you want to delete \"\(ref.displayName)\"? This action cannot be undone."),
            confirmTitle: String(localized: "Delete"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        let deleteItem = MenuLayout.item(.deleteMCPServer, confirmationOverride: deleteConfirmation)

        if surface == .leadingSwipe {
            return MenuPlan(sections: [])
        }
        if surface == .trailingSwipe {
            return MenuPlan(sections: [[.item(deleteItem)]])
        }

        let header = place.screen == .mcpToolsRow ? ref.displayName : nil
        var group1: [MenuPlanNode] = []
        if ref.requiresLogin {
            group1.append(.item(MenuLayout.item(ref.isLoggedIn ? .signOutMCPServer : .signInMCPServer)))
        }
        group1.append(.item(MenuLayout.item(ref.isEnabled ? .disableMCPServer : .enableMCPServer)))
        group1.append(.item(MenuLayout.item(.verifyMCPServerConfig)))
        let group2: [MenuPlanNode] = [.item(MenuLayout.item(.exportMCPServer))]
        let group3: [MenuPlanNode] = [.item(deleteItem)]
        return MenuPlan(header: header, sections: [group1, group2, group3])
    }

    // MARK: - Evaluation

    private static func planEvaluationSession(
        _ ref: MenuEvaluationSessionRef,
        place: MenuPlace,
        surface: MenuSurface,
    ) -> MenuPlan {
        let deleteConfirmation = MenuConfirmation(
            title: String(localized: "Delete Evaluation"),
            message: ref.title.isEmpty
                ? String(localized: "Are you sure you want to delete this evaluation? This action cannot be undone.")
                : String(localized: "Are you sure you want to delete \"\(ref.title)\"? This action cannot be undone."),
            confirmTitle: String(localized: "Delete"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        let deleteItem = MenuLayout.item(.deleteEvaluationSession, confirmationOverride: deleteConfirmation)

        if surface == .leadingSwipe {
            return MenuPlan(sections: [])
        }
        if surface == .trailingSwipe {
            return MenuPlan(sections: [[.item(deleteItem)]])
        }

        let header = place.screen == .evaluationHistoryRow ? ref.title : nil
        var group1: [MenuPlanNode] = []
        if place.screen != .evaluationStatusBar {
            group1.append(.item(MenuLayout.item(.openEvaluationSession)))
        }
        group1.append(.item(MenuLayout.item(.exportEvaluationSession)))
        let group2: [MenuPlanNode] = [.item(deleteItem)]
        return MenuPlan(header: header, sections: [group1, group2])
    }

    private static func planEvaluationCase(
        _ ref: MenuEvaluationCaseRef,
        place: MenuPlace,
    ) -> MenuPlan {
        let deleteConfirmation = MenuConfirmation(
            title: String(localized: "Delete Case"),
            message: ref.title.isEmpty
                ? String(localized: "Are you sure you want to delete this case? This action cannot be undone.")
                : String(localized: "Are you sure you want to delete \"\(ref.title)\"? This action cannot be undone."),
            confirmTitle: String(localized: "Delete"),
            cancelTitle: String(localized: "Cancel"),
            isDestructive: true,
        )
        let header = place.screen == .evaluationCaseCard ? ref.title : nil
        let group1: [MenuPlanNode] = switch ref.outcome {
        case .pass:
            [.item(MenuLayout.item(.markEvaluationCaseFailure))]
        case .fail:
            [.item(MenuLayout.item(.markEvaluationCaseSuccess))]
        case .pending:
            [
                .item(MenuLayout.item(.markEvaluationCaseSuccess)),
                .item(MenuLayout.item(.markEvaluationCaseFailure)),
            ]
        }
        var group2: [MenuPlanNode] = []
        if ref.canRerun {
            group2.append(.item(MenuLayout.item(.rerunEvaluationCase)))
        }
        let group3: [MenuPlanNode] = [.item(MenuLayout.item(.deleteEvaluationCase, confirmationOverride: deleteConfirmation))]
        return MenuPlan(header: header, sections: [group1, group2, group3])
    }

    // MARK: - Log Entry & Pages

    private static func planLogEntry(_ ref: MenuLogEntryRef) -> MenuPlan {
        var group1: [MenuPlanNode] = [.item(MenuLayout.item(.copyLogLine))]
        if ref.hasBody {
            group1.append(.item(MenuLayout.item(.copyLogMessage)))
        }
        return MenuPlan(header: ref.timestampText, sections: [group1])
    }

    private static func planPage(
        _ page: MenuPage,
        place: MenuPlace,
        facts: MenuFacts,
    ) -> MenuPlan {
        switch page {
        case .logViewer:
            var filterGroup: [MenuPlanNode] = []
            if !facts.logFilterChoices.isEmpty {
                let levelItems = MenuLayout.choiceItems(
                    action: .filterLogLevel,
                    choices: facts.logFilterChoices,
                )
                filterGroup.append(.submenu(MenuLayout.submenu(.filterLogLevel, sections: [levelItems], firstPickIsDefault: false)))
            }
            if !facts.loaded.contains(.logCategories) {
                filterGroup.append(.pending(.filterLogCategory, title: String(localized: "Filter by Category")))
            } else {
                let categoryItems = MenuLayout.choiceItems(
                    action: .filterLogCategory,
                    choices: facts.logCategoryChoices,
                    emptyPlaceholderTitle: String(localized: "No categories"),
                )
                filterGroup.append(.submenu(MenuLayout.submenu(.filterLogCategory, sections: [categoryItems], firstPickIsDefault: false)))
            }
            let utilityGroup: [MenuPlanNode] = [
                .item(MenuLayout.item(.refreshLogs)),
                .item(MenuLayout.item(.shareLogs, isDisabled: !facts.hasLogs)),
            ]
            let destructiveGroup: [MenuPlanNode] = [
                .item(MenuLayout.item(.clearLogs, isDisabled: !facts.hasLogs)),
            ]
            return MenuPlan(sections: [filterGroup, utilityGroup, destructiveGroup])

        case .sidebar:
            let templateItems = MenuLayout.choiceItems(
                action: .newChatWithTemplate,
                choices: facts.templates,
                emptyPlaceholderTitle: String(localized: "No Chat Templates"),
            )
            let createGroup: [MenuPlanNode] = [
                .item(MenuLayout.item(.newChat)),
                .submenu(MenuLayout.submenu(.newChatWithTemplate, sections: [templateItems], firstPickIsDefault: false)),
            ]
            var organizeGroup: [MenuPlanNode] = []
            if !place.isSelecting {
                organizeGroup.append(.item(MenuLayout.item(.selectSidebarItems)))
            }
            organizeGroup.append(.item(MenuLayout.item(.searchConversations)))
            return MenuPlan(sections: [createGroup, organizeGroup])

        case .chat:
            return MenuPlan(sections: [[
                .item(MenuLayout.item(.newChat)),
                .item(MenuLayout.item(.searchConversations)),
            ]])

        case .modelList, .modelEditor, .chatTemplateList, .chatTemplateEditor,
             .mcpTools, .mcpEditor, .evaluationAssistant, .evaluationStatus,
             .evaluationCaseDetail, .evaluationHistory, .hubModelDownload:
            return MenuPlan(sections: [])
        }
    }
}
