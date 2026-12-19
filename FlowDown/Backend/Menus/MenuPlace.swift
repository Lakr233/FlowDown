import Foundation

struct MenuPlace: Hashable, Sendable {
    enum Screen: String, CaseIterable, Hashable, Sendable {
        case sidebarRow
        case sidebarBar
        case chatTitleBar
        case searchResultRow
        case messageRow
        case messageAttachmentTile
        case toolAttachmentsRow
        case traceSearchRow
        case inputQuickBar
        case modelListRow
        case modelListBar
        case modelEditorBar
        case chatTemplateListRow
        case chatTemplateListBar
        case chatTemplateEditorBar
        case mcpToolsRow
        case mcpToolsBar
        case mcpEditorBar
        case logViewerRow
        case logViewerBar
        case evaluationAssistantBar
        case evaluationStatusBar
        case evaluationCaseCard
        case evaluationCaseDetailBar
        case evaluationHistoryRow
        case evaluationHistoryBar
        case hubModelDownloadBar
        case translationProvider
        case mainMenuBar
    }

    var screen: Screen
    var isSelecting: Bool
    var isMacCatalyst: Bool
    var isSidebarCollapsed: Bool

    init(
        screen: Screen,
        isSelecting: Bool = false,
        isMacCatalyst: Bool = false,
        isSidebarCollapsed: Bool = false,
    ) {
        self.screen = screen
        self.isSelecting = isSelecting
        self.isMacCatalyst = isMacCatalyst
        self.isSidebarCollapsed = isSidebarCollapsed
    }
}
