import Foundation
import UIKit

enum DuoBarPriority: String, CaseIterable, Hashable, Sendable {
    case high
    case standard
    case low
}

extension UIBarButtonItem {
    @MainActor
    @discardableResult
    func keepsOutOfOverflow() -> Self {
        applyDuoPriority(.high)
    }

    @MainActor
    @discardableResult
    func yieldsToOverflow() -> Self {
        applyDuoPriority(.low)
    }

    @MainActor
    @discardableResult
    func applyDuoPriority(_ priority: DuoBarPriority) -> Self {
        #if FLOWDOWN_HAS_RESERVED_REGIONS && !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *) {
                switch priority {
                case .high:
                    visibilityPriority = .high
                case .standard:
                    visibilityPriority = .standard
                case .low:
                    visibilityPriority = .low
                }
            }
        #endif
        return self
    }

    /// Creates a bar button item guaranteed to carry a non-empty `title`, `accessibilityLabel`,
    /// and Duo `visibilityPriority`, remaining compatible with both iOS 26/27 system bars and
    /// `FadeBarNavigationController`.
    @MainActor
    static func duoItem(
        title: String,
        symbol: String? = nil,
        accessibilityLabel: String? = nil,
        priority: DuoBarPriority = .standard,
        primaryAction: UIAction? = nil,
        menu: UIMenu? = nil,
    ) -> UIBarButtonItem {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedA11y = accessibilityLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = String(localized: "More Actions")
        let effectiveTitle = !trimmedTitle.isEmpty ? trimmedTitle : (!trimmedA11y.isEmpty ? trimmedA11y : fallback)
        let effectiveA11y = !trimmedA11y.isEmpty ? trimmedA11y : effectiveTitle
        let image = symbol.flatMap { $0.isEmpty ? nil : UIImage(systemName: $0) }

        let item = UIBarButtonItem(
            title: effectiveTitle,
            image: image,
            primaryAction: primaryAction,
            menu: menu,
        )
        item.title = effectiveTitle
        item.accessibilityLabel = effectiveA11y
        return item.applyDuoPriority(priority)
    }
}
