import Combine
import Foundation
import Storage
import UIKit

struct MenuCommandSpec: Hashable, Sendable {
    var action: MenuActionID
    var title: String
    var symbol: String
    var shortcut: MenuShortcut
    var isDestructive: Bool
}

enum MenuCommands {
    struct SidebarConversationEntry: Hashable, Sendable {
        var id: String
        var isFavorite: Bool
        var creation: Date

        init(id: String, isFavorite: Bool, creation: Date) {
            self.id = id
            self.isFavorite = isFavorite
            self.creation = creation
        }
    }

    static var allSpecs: [MenuCommandSpec] {
        MenuCatalogue.all.compactMap { def in
            guard let shortcut = def.shortcut else { return nil }
            return MenuCommandSpec(
                action: def.id,
                title: def.title,
                symbol: def.symbol,
                shortcut: shortcut,
                isDestructive: def.isDestructive,
            )
        }
    }

    static func spec(for action: MenuActionID) -> MenuCommandSpec? {
        allSpecs.first { $0.action == action }
    }

    /// Single-source sidebar ordering: favorites first, then remaining conversations grouped by
    /// calendar day descending while preserving each group's relative order.
    static func sidebarOrderedIdentifiers(
        _ entries: some Sequence<SidebarConversationEntry>,
        calendar: Calendar = .current,
    ) -> [String] {
        let items = Array(entries)
        let favorites = items.filter(\.isFavorite).map(\.id)
        let regular = items.filter { !$0.isFavorite }
        let byDay = Dictionary(grouping: regular) { calendar.startOfDay(for: $0.creation) }
        let orderedRegular = byDay.keys.sorted(by: >).flatMap { day in
            (byDay[day] ?? []).map(\.id)
        }
        return favorites + orderedRegular
    }

    static func sidebarOrderedIdentifiers(
        _ conversations: some Collection<Conversation>,
        calendar: Calendar = .current,
    ) -> [Conversation.ID] {
        sidebarOrderedIdentifiers(
            conversations.map {
                SidebarConversationEntry(id: $0.id, isFavorite: $0.isFavorite, creation: $0.creation)
            },
            calendar: calendar,
        )
    }

    /// Yields shortcuts when a modal presentation covers the window, or when bare/text-yielding keys
    /// would interfere with text entry and CJK IME candidate selection.
    static func shouldYieldShortcut(
        _ shortcut: MenuShortcut,
        isEditingText: Bool,
        hasModalPresentation: Bool,
    ) -> Bool {
        if hasModalPresentation {
            return true
        }
        if isEditingText, shortcut.yieldsWhenEditingText || shortcut.modifiers.isEmpty {
            return true
        }
        return false
    }
}

/// Observes chat template catalog changes and triggers `UIMenuSystem.main.setNeedsRebuild()`
/// so Mac menu bar template shortcuts stay synchronized without restarting the app.
@MainActor
final class MenuCommandsRebuildObserver {
    private var cancellable: AnyCancellable?

    init<P: Publisher>(
        publisher: P,
        onRebuild: @escaping @MainActor () -> Void = {
            UIMenuSystem.main.setNeedsRebuild()
        },
    ) where P.Failure == Never {
        cancellable = publisher.sink { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    onRebuild()
                }
            } else {
                Task { @MainActor in
                    onRebuild()
                }
            }
        }
    }

    convenience init(
        onRebuild: @escaping @MainActor () -> Void = {
            UIMenuSystem.main.setNeedsRebuild()
        },
    ) {
        self.init(
            publisher: ChatTemplateManager.shared.$templates.dropFirst(),
            onRebuild: onRebuild,
        )
    }

    func invalidate() {
        cancellable?.cancel()
        cancellable = nil
    }
}
