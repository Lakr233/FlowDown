import SnapKit
import UIKit

class FadeBarNavigationController: UINavigationController {
    #if !targetEnvironment(macCatalyst)
        private static let backItemTag = 0x0FAD_EBAC
        private let topEdgeBlur = ProgressiveBlurView()
        private var floatingItems: Set<ObjectIdentifier> = []
        private var styledItems: [ObjectIdentifier: [ObjectIdentifier]] = [:]
        private var replacedItems: [ObjectIdentifier: (item: UIBarButtonItem, observations: [NSKeyValueObservation])] = [:]

        /// Pins the outer sheet size when presented as a fixed-size modal so bar height or
        /// child transitions never alter the sheet dimensions.
        var pinnedPreferredContentSize: CGSize? {
            didSet {
                super.preferredContentSize = pinnedPreferredContentSize ?? .zero
            }
        }

        override var preferredContentSize: CGSize {
            get { pinnedPreferredContentSize ?? super.preferredContentSize }
            set {
                if pinnedPreferredContentSize == nil {
                    super.preferredContentSize = newValue
                }
            }
        }

        override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
            guard pinnedPreferredContentSize == nil else { return }
            super.preferredContentSizeDidChange(forChildContentContainer: container)
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            let appearance = UINavigationBarAppearance()
            appearance.configureWithTransparentBackground()
            appearance.shadowColor = .clear
            appearance.shadowImage = UIImage()
            appearance.titleTextAttributes = [.font: UIFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: UIColor.label]
            navigationBar.standardAppearance = appearance
            navigationBar.scrollEdgeAppearance = appearance
            navigationBar.compactAppearance = appearance
            navigationBar.compactScrollEdgeAppearance = appearance
            view.insertSubview(topEdgeBlur, belowSubview: navigationBar)
            interactivePopGestureRecognizer?.delegate = self
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            layoutTopEdgeBlur()
            viewControllers.forEach { applyFloatingChrome(to: $0) }
        }

        private func layoutTopEdgeBlur() {
            if let edgeIndex = view.subviews.firstIndex(of: topEdgeBlur),
               let barIndex = view.subviews.firstIndex(of: navigationBar),
               edgeIndex + 1 != barIndex
            {
                view.insertSubview(topEdgeBlur, belowSubview: navigationBar)
            }
            let bar = navigationBar.frame
            var buttonBottom = view.safeAreaInsets.top
            if !navigationBar.isHidden {
                buttonBottom = min(bar.maxY, bar.minY + FloatingChrome.buttonSize)
                if let field = topViewController?.navigationItem.searchController?.searchBar.searchTextField,
                   field.window != nil, !field.isHidden, field.isDescendant(of: navigationBar)
                {
                    buttonBottom = max(buttonBottom, min(bar.maxY, field.convert(field.bounds, to: view).maxY))
                }
            }
            var isVerticalBar = bar.height > bar.width
            // `verticalBarEdge` requires the iOS 27.1 SDK (Swift 6.4.2+ / Xcode 27.2).
            #if !targetEnvironment(macCatalyst) && compiler(>=6.4.2)
                if #available(iOS 27.1, *), traitCollection.verticalBarEdge != .unspecified { isVerticalBar = true }
            #endif
            topEdgeBlur.isHidden = navigationBar.isHidden || isVerticalBar
            topEdgeBlur.layoutAsBarEdge(CGRect(x: 0, y: 0, width: view.bounds.width, height: FloatingChrome.pageEdgeHeight(controlBottom: buttonBottom)))
        }

        override func pushViewController(_ viewController: UIViewController, animated: Bool) {
            applyFloatingChrome(to: viewController, isRoot: viewControllers.isEmpty)
            super.pushViewController(viewController, animated: animated)
        }

        override func setViewControllers(_ viewControllers: [UIViewController], animated: Bool) {
            for (index, controller) in viewControllers.enumerated() { applyFloatingChrome(to: controller, isRoot: index == 0) }
            super.setViewControllers(viewControllers, animated: animated)
        }

        private func applyFloatingChrome(to controller: UIViewController, isRoot: Bool? = nil) {
            if controller.isViewLoaded { configureSystemTopEdge(in: controller) }
            guard !FloatingChrome.usesSystemGlass else { return }
            restyleItems(of: controller, isRoot: isRoot ?? (viewControllers.first === controller))
        }

        private func configureSystemTopEdge(in controller: UIViewController) {
            if let scrollView = controller.contentScrollView(for: .top) {
                FloatingChrome.configureTopEdge(of: scrollView)
                return
            }
            var queue: [UIView] = [controller.view]
            for _ in 0 ..< 4 where !queue.isEmpty {
                queue = queue.flatMap { view -> [UIView] in
                    if let scrollView = view as? UIScrollView {
                        FloatingChrome.configureTopEdge(of: scrollView)
                        return []
                    }
                    return view.subviews
                }
            }
        }

        private func restyleItems(of controller: UIViewController, isRoot: Bool) {
            let item = controller.navigationItem
            let left = item.leftBarButtonItems ?? []
            let right = item.rightBarButtonItems ?? []
            let key = ObjectIdentifier(item)
            guard styledItems[key] != (left + right).map(ObjectIdentifier.init) else { return }

            var newLeft = left.map(floatingItem(for:))
            let newRight = right.map(floatingItem(for:))
            if !isRoot, !newLeft.contains(where: { $0.tag == Self.backItemTag }),
               !item.hidesBackButton, left.isEmpty || item.leftItemsSupplementBackButton
            {
                newLeft.insert(makeBackItem(), at: 0)
                item.hidesBackButton = true
            }
            if newLeft.map(ObjectIdentifier.init) != left.map(ObjectIdentifier.init) { item.leftBarButtonItems = newLeft }
            if newRight.map(ObjectIdentifier.init) != right.map(ObjectIdentifier.init) { item.rightBarButtonItems = newRight }
            styledItems[key] = (newLeft + newRight).map(ObjectIdentifier.init)
        }

        private func makeBackItem() -> UIBarButtonItem {
            let button = FloatingIconButton(systemName: "chevron.left")
            button.accessibilityLabel = String(localized: "Back")
            button.addAction(UIAction { [weak self] _ in self?.popViewController(animated: true) }, for: .touchUpInside)
            let item = barItem(wrapping: button)
            item.tag = Self.backItemTag
            item.accessibilityLabel = button.accessibilityLabel
            return item
        }

        private func floatingItem(for item: UIBarButtonItem) -> UIBarButtonItem {
            guard !floatingItems.contains(ObjectIdentifier(item)), item.customView == nil else { return item }
            let button: UIButton
            if let image = item.image {
                button = FloatingIconButton(image: image.applyingSymbolConfiguration(FloatingChrome.iconConfiguration) ?? image)
            } else if let title = item.title, !title.isEmpty {
                var config = UIButton.Configuration.plain()
                var attributed = AttributedString(title)
                attributed.font = .systemFont(ofSize: 17, weight: item.style == .done ? .semibold : .regular)
                config.attributedTitle = attributed
                config.baseForegroundColor = .label
                config.contentInsets = .init(top: 0, leading: 16, bottom: 0, trailing: 16)
                config.titleLineBreakMode = .byTruncatingTail
                button = UIButton(configuration: config)
                button.tintColor = .label
            } else {
                return item
            }
            button.accessibilityLabel = item.accessibilityLabel ?? item.title
            button.isEnabled = item.isEnabled
            button.menu = item.menu
            button.showsMenuAsPrimaryAction = item.menu != nil && item.primaryAction == nil && item.action == nil

            let wrapped = barItem(wrapping: button)
            wrapped.accessibilityLabel = button.accessibilityLabel
            if let primaryAction = item.primaryAction {
                button.addAction(UIAction { [weak wrapped] _ in primaryAction.performWithSender(wrapped, target: nil) }, for: .touchUpInside)
            } else if let action = item.action {
                button.addAction(UIAction { [weak wrapped, weak target = item.target] _ in
                    UIApplication.shared.sendAction(action, to: target, from: wrapped, for: nil)
                }, for: .touchUpInside)
            }
            replacedItems[ObjectIdentifier(wrapped)] = (item, [
                item.observe(\.isEnabled, options: [.new]) { [weak button] item, _ in MainActor.assumeIsolated { button?.isEnabled = item.isEnabled } },
                item.observe(\.menu, options: [.new]) { [weak button] item, _ in MainActor.assumeIsolated { button?.menu = item.menu } },
            ])
            return wrapped
        }

        private func barItem(wrapping button: UIButton) -> UIBarButtonItem {
            let surface = button.wrappedInFloatingButtonSurface()
            surface.snp.makeConstraints { make in
                make.height.equalTo(FloatingChrome.buttonSize)
                if button is FloatingIconButton { make.width.equalTo(FloatingChrome.buttonSize) }
                else { make.width.greaterThanOrEqualTo(FloatingChrome.buttonSize) }
            }
            let item = UIBarButtonItem(customView: surface)
            if #available(iOS 26, *) { item.hidesSharedBackground = true }
            floatingItems.insert(ObjectIdentifier(item))
            return item
        }
    #endif
}

#if !targetEnvironment(macCatalyst)
    extension FadeBarNavigationController: UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer !== interactivePopGestureRecognizer || (viewControllers.count > 1 && transitionCoordinator == nil)
        }
    }
#endif
