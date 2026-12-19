import UIKit

/// Minimal UIKit-only helper shared between `FlowDown` and `FlowDownTranslationProvider`
/// to attach a live `.uncached` deferred menu to a `UIButton` without reassigning `button.menu`.
@MainActor
enum DeferredButtonMenuHost {
    static func attachUncached(
        to button: UIButton,
        showsMenuAsPrimaryAction: Bool = true,
        elements: @escaping @MainActor () -> [UIMenuElement],
    ) {
        button.showsMenuAsPrimaryAction = showsMenuAsPrimaryAction
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { completion in
                completion(elements())
            },
        ])
    }
}
