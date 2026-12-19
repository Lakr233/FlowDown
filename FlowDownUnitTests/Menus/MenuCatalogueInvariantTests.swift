@preconcurrency @testable import FlowDown
import Foundation
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct MenuCatalogueInvariantTests {
    @Test
    func everyActionIDIsDeclaredExactlyOnce() {
        let definitions = MenuCatalogue.all
        let ids = definitions.map(\.id)
        #expect(ids.count == Set(ids).count)
        #expect(Set(ids) == Set(MenuActionID.allCases))
    }

    @Test
    func everyActionAndChoicePresetHasValidSFSymbol() {
        for def in MenuCatalogue.all {
            #expect(!def.symbol.isEmpty, "Action \(def.id.rawValue) must declare an SF Symbol")
            #expect(UIImage(systemName: def.symbol) != nil, "Invalid SF Symbol \(def.symbol) for \(def.id.rawValue)")
        }
        for choice in MenuFacts.defaultCapturePresets + MenuFacts.defaultRewriteChoices {
            #expect(!choice.symbol.isEmpty, "Choice \(choice.id) must declare an SF Symbol")
            #expect(UIImage(systemName: choice.symbol) != nil, "Invalid SF Symbol \(choice.symbol) for \(choice.id)")
        }
    }

    @Test
    func destructiveConfirmationAndSwipeShortTitleInvariantsHold() {
        for def in MenuCatalogue.all where def.isDestructive {
            let isExempt = MenuCatalogue.destructiveConfirmationExempt.contains(def.id)
            if isExempt {
                #expect(def.confirmation == nil, "Exempt destructive action \(def.id.rawValue) should not require confirmation")
            } else {
                #expect(def.confirmation != nil, "Destructive action \(def.id.rawValue) must declare confirmation")
                #expect(def.confirmation?.title.isEmpty == false)
                #expect(def.confirmation?.message.isEmpty == false)
                #expect(def.confirmation?.confirmTitle.isEmpty == false)
                #expect(def.confirmation?.cancelTitle.isEmpty == false)
            }
            #expect(def.shortTitle?.isEmpty == false, "Destructive action \(def.id.rawValue) must have a non-empty shortTitle")
        }

        for actionID in MenuCatalogue.swipeEligibleActions {
            let def = MenuCatalogue.definition(for: actionID)
            #expect(def.shortTitle?.isEmpty == false, "Swipe-eligible action \(actionID.rawValue) must have a non-empty shortTitle")
        }
    }

    @Test
    func zeroMiddleDotJoinersInAllActionCopyAndChineseLocalization() {
        let forbiddenDots: [Character] = ["\u{00B7}", "\u{2022}"]
        func hasForbiddenDot(_ text: String) -> Bool {
            text.contains { forbiddenDots.contains($0) }
        }

        for def in MenuCatalogue.all {
            #expect(!hasForbiddenDot(def.title), "Forbidden middle dot or bullet in title of \(def.id.rawValue)")
            if let shortTitle = def.shortTitle {
                #expect(!hasForbiddenDot(shortTitle), "Forbidden middle dot or bullet in shortTitle of \(def.id.rawValue)")
            }
            if let confirmation = def.confirmation {
                #expect(!hasForbiddenDot(confirmation.title))
                #expect(!hasForbiddenDot(confirmation.message))
                #expect(!hasForbiddenDot(confirmation.confirmTitle))
                #expect(!hasForbiddenDot(confirmation.cancelTitle))
            }
        }

        for choice in MenuFacts.defaultCapturePresets + MenuFacts.defaultRewriteChoices {
            #expect(!hasForbiddenDot(choice.title), "Forbidden middle dot or bullet in choice \(choice.id)")
        }

        if let zhPath = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"),
           let zhBundle = Bundle(path: zhPath)
        {
            let sampleKeys = [
                "Remove Icon",
                "Delete Conversations",
                "Save All Images",
                "Quick Look",
                "Copy Image",
                "Add to Input",
                "New Chat with Model",
                "Export Evaluation",
                "Delete Evaluation",
                "Delete Case",
                "Copy Line",
                "Clear Logs",
                "Focus Input",
                "Toggle Tools",
            ]
            for key in sampleKeys {
                let localized = zhBundle.localizedString(forKey: key, value: nil, table: nil)
                #expect(!localized.isEmpty)
                #expect(!hasForbiddenDot(localized), "Forbidden middle dot or bullet in zh-Hans for \(key)")
            }
        }
    }

    @Test
    func structuralInvariantsHoldAcrossSubjectPlaceSurfaceMatrix() {
        let convID = "fdconv-pending:2026-12/2026-12-19/08-00-00-abcd.fdconv"
        let legacyConvID = "Conv-Legacy-UPPER-544"
        let msgID = "pi-msg-42"
        let mcpID = "mcp-github-prod"
        let templateID = UUID()
        let evalID = UUID()

        let subjects: [MenuSubject] = [
            .conversation(MenuConversationRef(id: convID, title: "Empty", creationDateText: "Today", isEmpty: true)),
            .conversation(MenuConversationRef(id: convID, title: "Active", creationDateText: "Today", isFavorite: true, hasCustomIcon: true, isEmpty: false, isRunning: true)),
            .conversation(MenuConversationRef(id: legacyConvID, title: "ReadOnly", creationDateText: "Today", isEmpty: false, isFailedMigrationReadOnly: true)),
            .conversations([
                MenuConversationRef(id: convID, title: "One", isEmpty: false),
                MenuConversationRef(id: legacyConvID, title: "Two", isEmpty: false),
            ]),
            .message(MenuMessageRef(id: msgID, conversationID: convID, role: .user, hasText: true, canRetry: true, canRedoEdit: true, followingMessageCount: 2)),
            .message(MenuMessageRef(id: msgID, conversationID: convID, role: .assistant, hasText: false, hasAttachments: true, imageCount: 1, canRetry: true, followingMessageCount: 1)),
            .message(MenuMessageRef(id: msgID, conversationID: convID, role: .assistant, hasText: true, isFailedMigrationReadOnly: true)),
            .message(MenuMessageRef(id: "hint-1", conversationID: convID, role: .hint, hasText: true)),
            .message(MenuMessageRef(id: "err-1", conversationID: convID, role: .error, hasText: true, canRetry: false, canRedoEdit: false, canRewrite: false, canEdit: false)),
            .messageAttachment(MenuAttachmentRef(id: "img-1", messageID: msgID, conversationID: convID, kind: .image, fileName: "photo.png")),
            .messageAttachment(MenuAttachmentRef(id: "doc-1", messageID: msgID, conversationID: convID, kind: .file, fileName: "notes.pdf", isFailedMigrationReadOnly: true)),
            .toolAttachments(messageID: msgID, conversationID: convID, imageCount: 3),
            .traceSearchSource(MenuTraceSourceRef(id: "https://example.com/a", host: "example.com", urlString: "https://example.com/a", opensInBrowser: true)),
            .traceSearchSource(MenuTraceSourceRef(id: "flowdown://open", host: "open", urlString: "flowdown://open", opensInBrowser: false)),
            .model(MenuModelRef(id: "local-1", displayName: "Qwen", isLocal: true, modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit")),
            .model(MenuModelRef(id: "cloud-1", displayName: "GPT", isLocal: false, modelIdentifier: "gpt-4.1", canDuplicate: true)),
            .chatTemplate(MenuChatTemplateRef(id: templateID, name: "Translator")),
            .mcpServer(MenuMCPServerRef(id: mcpID, displayName: "GitHub", isEnabled: true, requiresLogin: true, isLoggedIn: false)),
            .mcpServer(MenuMCPServerRef(id: mcpID, displayName: "Linear", isEnabled: false, requiresLogin: true, isLoggedIn: true)),
            .evaluationSession(MenuEvaluationSessionRef(id: evalID, title: "Bench")),
            .evaluationCase(MenuEvaluationCaseRef(id: "c1", sessionID: evalID, title: "Case 1", outcome: .pass, canRerun: true)),
            .evaluationCase(MenuEvaluationCaseRef(id: "c2", sessionID: evalID, title: "Case 2", outcome: .fail, canRerun: false)),
            .evaluationCase(MenuEvaluationCaseRef(id: "c3", sessionID: evalID, title: "Case 3", outcome: .pending, canRerun: true)),
            .logEntry(MenuLogEntryRef(id: "l1", timestampText: "2026-12-19T09:00:00Z", hasBody: true)),
            .page(.logViewer),
            .page(.sidebar),
            .page(.chat),
        ]

        let places: [MenuPlace] = [
            MenuPlace(screen: .sidebarRow),
            MenuPlace(screen: .chatTitleBar, isMacCatalyst: false, isSidebarCollapsed: false),
            MenuPlace(screen: .chatTitleBar, isMacCatalyst: true, isSidebarCollapsed: true),
            MenuPlace(screen: .searchResultRow),
            MenuPlace(screen: .messageRow),
            MenuPlace(screen: .messageAttachmentTile),
            MenuPlace(screen: .toolAttachmentsRow),
            MenuPlace(screen: .traceSearchRow),
            MenuPlace(screen: .modelListRow),
            MenuPlace(screen: .modelEditorBar),
            MenuPlace(screen: .chatTemplateListRow),
            MenuPlace(screen: .chatTemplateEditorBar),
            MenuPlace(screen: .mcpToolsRow),
            MenuPlace(screen: .evaluationHistoryRow),
            MenuPlace(screen: .evaluationStatusBar),
            MenuPlace(screen: .evaluationCaseCard),
            MenuPlace(screen: .logViewerBar),
        ]

        let surfaces: [MenuSurface] = [.contextMenu, .barButton, .leadingSwipe, .trailingSwipe, .voiceOver]

        let factsVariants: [MenuFacts] = [
            MenuFacts(
                templates: [MenuChoice(id: "t1", title: "Writer", symbol: "doc.text")],
                logFilterChoices: [
                    MenuChoice(id: "debug", title: "Debug", isSelected: true),
                    MenuChoice(id: "error", title: "Error", isSelected: false),
                ],
                logCategoryChoices: [
                    MenuChoice(id: "UI", title: "UI", isSelected: false),
                ],
            ),
            MenuFacts(
                loaded: MenuFactKind.immediateDefaults,
                modelSupportsTools: false,
                templates: [],
                logFilterChoices: [MenuChoice(id: "info", title: "Info", isSelected: true)],
                logCategoryChoices: [],
                hasLogs: false,
            ),
        ]

        for subject in subjects {
            for place in places {
                for surface in surfaces {
                    for facts in factsVariants {
                        let plan = MenuPlanner.plan(subject: subject, place: place, surface: surface, facts: facts)
                        #expect(plan.maxSubmenuDepth <= 1, "Submenu depth exceeded 1 for \(plan.outline)")

                        for (sectionIndex, section) in plan.sections.enumerated() {
                            let destructiveFlags = section.map(\.isDestructive)
                            if destructiveFlags.contains(true) {
                                #expect(
                                    sectionIndex == plan.sections.count - 1,
                                    "Destructive section must be last in \(plan.outline)",
                                )
                                #expect(
                                    destructiveFlags.allSatisfy { $0 },
                                    "Destructive section must contain only destructive items in \(plan.outline)",
                                )
                            }

                            let nonEmptySymbols = section.map(\.symbol).filter { !$0.isEmpty }
                            #expect(
                                nonEmptySymbols.count == Set(nonEmptySymbols).count,
                                "Duplicate SF Symbols in section \(sectionIndex) of \(plan.outline): \(nonEmptySymbols)",
                            )

                            for node in section {
                                if case let .submenu(submenu) = node {
                                    for innerSection in submenu.sections {
                                        let innerSymbols = innerSection.map(\.symbol).filter { !$0.isEmpty }
                                        #expect(
                                            innerSymbols.count == Set(innerSymbols).count,
                                            "Duplicate SF Symbols inside submenu \(submenu.title): \(innerSymbols)",
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Test
    func huggingFaceModelURLBuildsExactRepositoryAddress() {
        let standard = MenuURLs.huggingFaceModelURL(modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit")
        #expect(standard?.absoluteString == "https://huggingface.co/mlx-community/Qwen2.5-7B-Instruct-4bit")

        let trimmed = MenuURLs.huggingFaceModelURL(modelIdentifier: "  /mlx-community/Llama-3.2-3B-Instruct/ \n ")
        #expect(trimmed?.absoluteString == "https://huggingface.co/mlx-community/Llama-3.2-3B-Instruct")

        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "   ") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "///") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "../escape") == nil)
        #expect(MenuURLs.huggingFaceModelURL(modelIdentifier: "owner//repo") == nil)
    }
}
