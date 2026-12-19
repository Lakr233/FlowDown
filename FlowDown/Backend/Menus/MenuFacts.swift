import Foundation

/// Separates fast synchronous in-memory/cache facts from deferred facts so menu open never blocks on network I/O
/// (preserving the Mac Catalyst cached-fetch contract from issues #221 and #243).
enum MenuFactKind: String, CaseIterable, Hashable, Sendable {
    case migrationReadOnly
    case modelCapabilities
    case templates
    case capturePresets
    case rewriteChoices
    case updateAvailability
    case logFilters
    case logCategories
    case deferredDetails

    static let immediateDefaults: Set<MenuFactKind> = [
        .migrationReadOnly,
        .modelCapabilities,
        .templates,
        .capturePresets,
        .rewriteChoices,
        .updateAvailability,
        .logFilters,
    ]

    static func loadedLater(for subject: MenuSubject) -> Set<MenuFactKind> {
        switch subject {
        case .page(.logViewer):
            [.logCategories]
        case .conversation:
            [.deferredDetails]
        default:
            []
        }
    }
}

struct MenuChoice: Hashable, Sendable {
    var id: String
    var title: String
    var symbol: String
    var isSelected: Bool
    var isDisabled: Bool

    init(
        id: String,
        title: String,
        symbol: String = "",
        isSelected: Bool = false,
        isDisabled: Bool = false,
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.isSelected = isSelected
        self.isDisabled = isDisabled
    }
}

struct MenuFacts: Hashable, Sendable {
    var loaded: Set<MenuFactKind>
    var isFailedMigrationReadOnly: Bool
    var hasAvailableChatModel: Bool
    var modelSupportsTools: Bool
    var templates: [MenuChoice]
    var capturePresets: [MenuChoice]
    var rewriteChoices: [MenuChoice]
    var canCheckForUpdates: Bool
    var logFilterChoices: [MenuChoice]
    var logCategoryChoices: [MenuChoice]
    var hasLogs: Bool
    var isAllFavorited: Bool

    init(
        loaded: Set<MenuFactKind> = Set(MenuFactKind.allCases),
        isFailedMigrationReadOnly: Bool = false,
        hasAvailableChatModel: Bool = true,
        modelSupportsTools: Bool = true,
        templates: [MenuChoice] = [],
        capturePresets: [MenuChoice] = MenuFacts.defaultCapturePresets,
        rewriteChoices: [MenuChoice] = MenuFacts.defaultRewriteChoices,
        canCheckForUpdates: Bool = false,
        logFilterChoices: [MenuChoice] = [],
        logCategoryChoices: [MenuChoice] = [],
        hasLogs: Bool = true,
        isAllFavorited: Bool = false,
    ) {
        self.loaded = loaded
        self.isFailedMigrationReadOnly = isFailedMigrationReadOnly
        self.hasAvailableChatModel = hasAvailableChatModel
        self.modelSupportsTools = modelSupportsTools
        self.templates = templates
        self.capturePresets = capturePresets
        self.rewriteChoices = rewriteChoices
        self.canCheckForUpdates = canCheckForUpdates
        self.logFilterChoices = logFilterChoices
        self.logCategoryChoices = logCategoryChoices
        self.hasLogs = hasLogs
        self.isAllFavorited = isAllFavorited
    }

    static var defaultCapturePresets: [MenuChoice] {
        [
            MenuChoice(id: "350", title: "\(String(localized: "Small")) (350pt)", symbol: "iphone"),
            MenuChoice(id: "750", title: "\(String(localized: "Medium")) (750pt)", symbol: "ipad"),
            MenuChoice(id: "1500", title: "\(String(localized: "Large")) (1500pt)", symbol: "desktopcomputer"),
        ]
    }

    static var defaultRewriteChoices: [MenuChoice] {
        [
            MenuChoice(id: "summarize", title: String(localized: "Summarize"), symbol: "text.quote"),
            MenuChoice(id: "moreDetails", title: String(localized: "Add More Details"), symbol: "plus.square"),
            MenuChoice(id: "makeProfessional", title: String(localized: "Make Professional"), symbol: "person.crop.circle.badge.checkmark"),
            MenuChoice(id: "makeFriendly", title: String(localized: "Make Friendly"), symbol: "person.crop.circle.badge.questionmark"),
            MenuChoice(id: "listKeyPointes", title: String(localized: "List Key Points"), symbol: "list.bullet"),
            MenuChoice(id: "drawTable", title: String(localized: "Draw Table"), symbol: "tablecells"),
        ]
    }
}
