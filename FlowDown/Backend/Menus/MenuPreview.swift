import Foundation
import UIKit

/// Single allowed `UITargetedPreview` helper for list cells and cards.
///
/// Note: The solid long-press message preview card and landing animation introduced in PRs #505/#506
/// remain in `MessageContextMenuPreview.swift` and `MessageListRowView.swift` and are intentionally preserved there.
@MainActor
enum MenuPreview {
    /// Builds a safe targeted preview for an attached view.
    /// Returns `nil` when `view` is detached (`view.window == nil`) so UIKit fades the menu out cleanly
    /// instead of throwing during fold/unfold or split-view transitions.
    static func targetedPreview(
        for view: UIView?,
        cornerRadius: CGFloat = 14,
        backgroundColor: UIColor = .secondarySystemBackground,
    ) -> UITargetedPreview? {
        guard let view, view.window != nil else {
            return nil
        }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = backgroundColor
        parameters.visiblePath = visiblePath(for: view, cornerRadius: cornerRadius)
        return UITargetedPreview(view: view, parameters: parameters)
    }

    static func dragParameters(
        for view: UIView,
        cornerRadius: CGFloat = 14,
        backgroundColor: UIColor = .secondarySystemBackground,
    ) -> UIDragPreviewParameters {
        let parameters = UIDragPreviewParameters()
        parameters.backgroundColor = backgroundColor
        parameters.visiblePath = visiblePath(for: view, cornerRadius: cornerRadius)
        return parameters
    }

    private static func visiblePath(for view: UIView, cornerRadius: CGFloat) -> UIBezierPath {
        let horizontalInsets = UIEdgeInsets(
            top: 0,
            left: view.safeAreaInsets.left,
            bottom: 0,
            right: view.safeAreaInsets.right,
        )
        let insetRect = view.bounds.inset(by: horizontalInsets)
        let rect = (insetRect.width > 0 && insetRect.height > 0) ? insetRect : view.bounds
        return UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
    }
}
