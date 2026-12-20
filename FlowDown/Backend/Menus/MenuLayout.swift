import Foundation

struct MenuPlanItem: Hashable, Sendable {
    var action: MenuActionID
    var payloadID: String?
    var title: String
    var shortTitle: String?
    var subtitle: String?
    var symbol: String
    var isDestructive: Bool
    var isDisabled: Bool
    var isSelected: Bool
    var confirms: Bool
    var confirmation: MenuConfirmation?

    init(
        action: MenuActionID,
        payloadID: String? = nil,
        title: String,
        shortTitle: String? = nil,
        subtitle: String? = nil,
        symbol: String,
        isDestructive: Bool = false,
        isDisabled: Bool = false,
        isSelected: Bool = false,
        confirms: Bool = false,
        confirmation: MenuConfirmation? = nil,
    ) {
        self.action = action
        self.payloadID = payloadID
        self.title = title
        self.shortTitle = shortTitle
        self.subtitle = subtitle
        self.symbol = symbol
        self.isDestructive = isDestructive
        self.isDisabled = isDisabled
        self.isSelected = isSelected
        self.confirms = confirms
        self.confirmation = confirmation
    }
}

/// One-level submenu. Because `sections` contains leaf `MenuPlanItem` values rather than recursive nodes,
/// nested submenus deeper than 1 level are structurally impossible.
struct MenuPlanSubmenu: Hashable, Sendable {
    var action: MenuActionID
    var title: String
    var symbol: String
    var sections: [[MenuPlanItem]]
    /// True only when the first item is an unambiguous default (never for pickers),
    /// ensuring VoiceOver never silently selects an arbitrary picker item.
    var firstPickIsDefault: Bool

    init(
        action: MenuActionID,
        title: String,
        symbol: String,
        sections: [[MenuPlanItem]],
        firstPickIsDefault: Bool = false,
    ) {
        self.action = action
        self.title = title
        self.symbol = symbol
        self.sections = sections
        self.firstPickIsDefault = firstPickIsDefault
    }
}

enum MenuPlanNode: Hashable, Sendable {
    case item(MenuPlanItem)
    case submenu(MenuPlanSubmenu)
    case pending(MenuActionID, title: String)

    var isDestructive: Bool {
        switch self {
        case let .item(item):
            item.isDestructive
        case let .submenu(submenu):
            submenu.sections.flatMap { $0 }.contains(where: \.isDestructive)
        case .pending:
            false
        }
    }

    var symbol: String {
        switch self {
        case let .item(item):
            item.symbol
        case let .submenu(submenu):
            submenu.symbol
        case .pending:
            ""
        }
    }
}

struct MenuPlan: Hashable, Sendable {
    var header: String?
    var sections: [[MenuPlanNode]]

    init(header: String? = nil, sections: [[MenuPlanNode]]) {
        let cleanedHeader = header?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.header = (cleanedHeader?.isEmpty == false) ? cleanedHeader : nil
        self.sections = sections.filter { !$0.isEmpty }
    }

    var isEmpty: Bool {
        sections.isEmpty
    }

    var maxSubmenuDepth: Int {
        for section in sections {
            for node in section {
                if case .submenu = node {
                    return 1
                }
            }
        }
        return 0
    }

    /// Human-readable single-line snapshot for unit tests:
    /// `«Header» [Item1|Item2] [Submenu >] [Pending ⏳] [Delete!⚠]`
    var outline: String {
        outline(expandingSubmenus: false)
    }

    func outline(expandingSubmenus: Bool) -> String {
        var parts: [String] = []
        if let header {
            parts.append("«\(header)»")
        }
        for section in sections {
            let rendered = section.map { renderNode($0, expandingSubmenus: expandingSubmenus) }
            parts.append("[" + rendered.joined(separator: "|") + "]")
        }
        return parts.joined(separator: " ")
    }

    private func renderNode(_ node: MenuPlanNode, expandingSubmenus: Bool) -> String {
        switch node {
        case let .item(item):
            return renderItem(item)
        case let .submenu(submenu):
            guard expandingSubmenus else {
                return "\(submenu.title) >"
            }
            let inner = submenu.sections
                .filter { !$0.isEmpty }
                .map { section in
                    "[" + section.map(renderItem).joined(separator: "|") + "]"
                }
                .joined(separator: " ")
            return "\(submenu.title) > (\(inner))"
        case let .pending(_, title):
            return "\(title) ⏳"
        }
    }

    private func renderItem(_ item: MenuPlanItem) -> String {
        var text = item.title
        if item.isDestructive { text += "!" }
        if item.confirms { text += "⚠" }
        if item.isDisabled { text += "⊘" }
        if item.isSelected { text += "✓" }
        return text
    }
}

enum MenuLayout {
    static func item(
        _ actionID: MenuActionID,
        payloadID: String? = nil,
        titleOverride: String? = nil,
        subtitle: String? = nil,
        isDisabled: Bool = false,
        isSelected: Bool = false,
        confirmsOverride: Bool? = nil,
        confirmationOverride: MenuConfirmation? = nil,
    ) -> MenuPlanItem {
        let def = MenuCatalogue.definition(for: actionID)
        let confirmation = confirmsOverride == false ? nil : (confirmationOverride ?? def.confirmation)
        let confirms = confirmsOverride ?? (confirmation != nil)
        return MenuPlanItem(
            action: actionID,
            payloadID: payloadID,
            title: titleOverride ?? def.title,
            shortTitle: def.shortTitle,
            subtitle: subtitle,
            symbol: def.symbol,
            isDestructive: def.isDestructive,
            isDisabled: isDisabled,
            isSelected: isSelected,
            confirms: confirms,
            confirmation: confirms ? confirmation : nil,
        )
    }

    static func choiceItems(
        action: MenuActionID,
        choices: [MenuChoice],
        emptyPlaceholderTitle: String? = nil,
    ) -> [MenuPlanItem] {
        if choices.isEmpty {
            guard let emptyPlaceholderTitle else { return [] }
            return [
                MenuPlanItem(
                    action: action,
                    payloadID: nil,
                    title: emptyPlaceholderTitle,
                    symbol: "",
                    isDestructive: false,
                    isDisabled: true,
                    isSelected: false,
                    confirms: false,
                    confirmation: nil,
                ),
            ]
        }
        return choices.map { choice in
            MenuPlanItem(
                action: action,
                payloadID: choice.id,
                title: choice.title,
                symbol: choice.symbol,
                isDestructive: false,
                isDisabled: choice.isDisabled,
                isSelected: choice.isSelected,
                confirms: false,
                confirmation: nil,
            )
        }
    }

    static func submenu(
        _ actionID: MenuActionID,
        sections: [[MenuPlanItem]],
        firstPickIsDefault: Bool? = nil,
    ) -> MenuPlanSubmenu {
        let def = MenuCatalogue.definition(for: actionID)
        let nonEmpty = sections.filter { !$0.isEmpty }
        return MenuPlanSubmenu(
            action: actionID,
            title: def.title,
            symbol: def.symbol,
            sections: nonEmpty,
            firstPickIsDefault: firstPickIsDefault ?? def.firstPickIsDefault,
        )
    }
}
