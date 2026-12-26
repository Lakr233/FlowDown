import AlertController
import Litext
import UIKit

extension String {
    var sanitizedFileName: String {
        components(separatedBy: CharacterSet(charactersIn: #"/\:?%*|"<>"#)).joined(separator: "_")
    }

    /// The name of a file people see: no path separators, no leading dot, which would hide it, and short enough for a
    /// suffix and an extension behind it.
    func fileNameStem(maxUTF8Bytes: Int = 200) -> String {
        let scalars = sanitizedFileName.unicodeScalars.map { scalar -> Unicode.Scalar in scalar.properties.generalCategory == .control ? "_" : scalar }
        let edges = CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines)
        var stem = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: edges)
        while stem.utf8.count > maxUTF8Bytes { stem.removeLast() }
        return stem.trimmingCharacters(in: edges)
    }

    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func textToImage(size: CGFloat) -> UIImage? {
        let nsString = self as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size)]
        let imageSize = nsString.size(withAttributes: attributes)
        guard imageSize.width > 0, imageSize.height > 0 else { return UIImage() }
        return UIGraphicsImageRenderer(size: imageSize).image { _ in nsString.draw(at: .zero, withAttributes: attributes) }
    }
}

extension NSAttributedString {
    static func highlightedString(
        text: String,
        searchTerm: String,
        baseAttributes: [NSAttributedString.Key: Any] = [:],
        highlightAttributes: [NSAttributedString.Key: Any] = [:],
    ) -> NSAttributedString {
        guard !searchTerm.isEmpty else { return NSAttributedString(string: text, attributes: baseAttributes) }
        let result = NSMutableAttributedString(string: text, attributes: baseAttributes)
        // Search `text` directly because lowercasing can change scalar length (e.g. "İ").
        var searchRange = text.startIndex ..< text.endIndex
        while let range = text.range(of: searchTerm, options: [.caseInsensitive], range: searchRange) {
            result.addAttributes(highlightAttributes, range: NSRange(range, in: text))
            searchRange = range.upperBound ..< text.endIndex
        }
        return result
    }
}

extension TextLabelView {
    func selectionContains(_ point: CGPoint, from view: UIView) -> Bool {
        (selectionGroup?.selectedSegments.map(\.label) ?? [self]).contains { $0.selectionContains($0.convert(point, from: view)) }
    }
}

extension UIApplication {
    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        if Thread.isMainThread {
            open(canOpenURL(url) ? url : URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
        } else {
            Task { @MainActor in self.openSettings() }
        }
    }
}

extension UIFont {
    class func rounded(ofSize size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        let systemFont = UIFont.systemFont(ofSize: size, weight: weight)
        return systemFont.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? systemFont
    }
}

extension UIView {
    func doWithAnimation(duration: TimeInterval = 0.5, _ execute: @escaping () -> Void, completion: @escaping () -> Void = {}) {
        layoutIfNeeded()
        // `allowUserInteraction` keeps continuous gestures alive; `beginFromCurrentState` retargets in-flight layout animations.
        UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 1.0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            execute()
            self.layoutIfNeeded()
        } completion: { _ in completion() }
    }

    func puddingAnimate() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        transform = CGAffineTransform(scaleX: 0.975, y: 0.975)
        doWithAnimation { self.transform = .identity }
    }

    func hideKeyboardWhenTappedAround() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tap.cancelsTouchesInView = false
        tap.delegate = DismissKeyboardTapDelegate.shared
        addGestureRecognizer(tap)
    }

    @objc func dismissKeyboard() { endEditing(true) }

    var nearestScrollView: UIScrollView? {
        var current = superview
        while let view = current {
            if let scrollView = view as? UIScrollView { return scrollView }
            current = view.superview
        }
        return nil
    }
}

extension UIViewController {
    func presentDeleteConfirmation(title: String.LocalizationValue, message: String.LocalizationValue, onConfirm: @escaping @MainActor () -> Void) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.addAction(title: "Cancel") { context.dispose() }
            context.addAction(title: "Delete", attribute: .accent) { context.dispose { onConfirm() } }
        }
        present(alert, animated: true)
    }

    var topMostController: UIViewController {
        var current: UIViewController = self
        while let presented = current.presentedViewController { current = presented }
        for name in ["topViewController", "visibleViewController", "contentViewController", "rootViewController", "selectedViewController", "detailViewController"] {
            let selector = NSSelectorFromString(name)
            if current.responds(to: selector), let next = current.perform(selector)?.takeUnretainedValue() as? UIViewController { current = next }
        }
        for child in current.children where child.view.frame == current.view.frame { current = child }
        return current
    }
}

extension UIBezierPath {
    static func continuousRoundedRect(_ rect: CGRect, cornerRadius: CGFloat) -> UIBezierPath {
        let e: CGFloat = 1.28195
        let c: [CGFloat] = [0.04641, 0.08715, 0.13357, 0.16296, 0.21505, 0.290086, 0.32461, 0.37801, 0.44576, 0.6074, 0.77037]
        let clamp = { (w: CGFloat, h: CGFloat) -> CGFloat in min(cornerRadius * e, min(w, h)) / e }
        let rTR = clamp(rect.width, rect.height)
        let rBR = clamp(rect.width, rect.height - rTR * e)
        let rBL = clamp(rect.width - rBR * e, rect.height)
        let rTL = clamp(rect.width - rTR * e, rect.height - rBL * e)

        let path = UIBezierPath()
        path.move(to: CGPoint(x: rect.origin.x + rTL * e, y: rect.origin.y))
        let corners: [(CGPoint, CGVector, CGVector, CGFloat)] = [
            (CGPoint(x: rect.width, y: rect.origin.y), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1), rTR),
            (CGPoint(x: rect.width, y: rect.height), CGVector(dx: 0, dy: 1), CGVector(dx: -1, dy: 0), rBR),
            (CGPoint(x: rect.origin.x, y: rect.height), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1), rBL),
            (CGPoint(x: rect.origin.x, y: rect.origin.y), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0), rTL),
        ]
        for (origin, t, n, r) in corners {
            let pt = { (base: CGPoint, dt: CGFloat, dn: CGFloat) in CGPoint(x: base.x + r * (dt * t.dx + dn * n.dx), y: base.y + r * (dt * t.dy + dn * n.dy)) }
            let p1 = CGPoint(x: origin.x - r * e * t.dx, y: origin.y - r * e * t.dy)
            let p2 = pt(p1, c[10], c[2])
            let p3 = pt(p2, c[7], c[7])
            let p4 = pt(p3, c[2], c[10])
            path.addLine(to: p1)
            path.addCurve(to: p2, controlPoint1: pt(p1, c[8], 0), controlPoint2: pt(p1, c[9], c[0]))
            path.addCurve(to: p3, controlPoint1: pt(p2, c[3], c[1]), controlPoint2: pt(p2, c[5], c[4]))
            path.addCurve(to: p4, controlPoint1: pt(p3, c[1], c[3]), controlPoint2: pt(p3, c[2], c[6]))
        }
        path.close()
        return path
    }
}

@MainActor
final class DismissKeyboardTapDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = DismissKeyboardTapDelegate()

    static func shouldDismiss(forTouchIn view: UIView?) -> Bool {
        var current = view
        while let node = current {
            if node is UITextField || node is UITextView || node is UIControl { return false }
            current = node.superview
        }
        return true
    }

    func gestureRecognizer(_: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        Self.shouldDismiss(forTouchIn: touch.view)
    }
}
