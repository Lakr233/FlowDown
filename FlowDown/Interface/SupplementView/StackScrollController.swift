import UIKit

open class StackScrollController: UIViewController {
    public let scrollView = UIScrollView()
    public let contentView = UIView()
    public let stackView = UIStackView()

    /// Inside a standard system `UINavigationController` on iOS (such as
    /// Settings), let UIKit manage the top/bottom safe-area scroll insets and
    /// scroll-edge effects natively so rows pass smoothly behind the system bar.
    /// Pages hosted in `FadeBarNavigationController` (or on Mac Catalyst) keep
    /// their existing manual layout untouched.
    private var usesSystemNavigationBar = false
    private var appliedBottomInset: CGFloat = 0
    private var keyboardOverlap: CGFloat = 0

    private var resolvesSystemNavigationBar: Bool {
        #if targetEnvironment(macCatalyst)
            return false
        #else
            guard let navigationController else { return false }
            return !(navigationController is FadeBarNavigationController)
        #endif
    }

    override open func viewDidLoad() {
        super.viewDidLoad()
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameWillChange(_:)), name: name, object: nil)
        }

        usesSystemNavigationBar = resolvesSystemNavigationBar

        view.backgroundColor = .background
        stackView.axis = .vertical
        stackView.distribution = .equalSpacing
        scrollView.clipsToBounds = true
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = usesSystemNavigationBar ? .automatic : .never
        scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 32, right: 0)

        view.addSubview(scrollView)
        scrollView.addSubview(contentView)
        contentView.addSubview(stackView)

        scrollView.snp.makeConstraints { make in
            if usesSystemNavigationBar {
                make.top.equalToSuperview()
            } else {
                make.top.equalTo(view.safeAreaLayoutGuide.snp.top)
            }
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            make.bottom.equalToSuperview()
        }
        contentView.snp.makeConstraints { make in
            make.edges.width.equalToSuperview()
            make.height.greaterThanOrEqualTo(view.safeAreaLayoutGuide)
        }
        if usesSystemNavigationBar {
            setContentScrollView(scrollView)
        }
        stackView.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.lessThanOrEqualToSuperview()
        }

        view.hideKeyboardWhenTappedAround()
        setupContentViews()

        for case let separator as SeparatorView in stackView.subviews {
            separator.snp.makeConstraints { make in
                make.height.equalTo(1)
                make.width.equalTo(stackView)
            }
        }
    }

    override open func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateBottomInset()
    }

    private func updateBottomInset() {
        let bottomInset = if usesSystemNavigationBar {
            // UIKit's automatic inset adjustment already accounts for the
            // bottom safe area; only add the extra keyboard height above it.
            max(0, keyboardOverlap - view.safeAreaInsets.bottom)
        } else {
            max(view.safeAreaInsets.bottom, keyboardOverlap)
        }
        let delta = bottomInset - appliedBottomInset
        guard delta != 0 else { return }
        appliedBottomInset = bottomInset
        scrollView.contentInset.bottom += delta
        scrollView.verticalScrollIndicatorInsets.bottom += delta
    }

    @objc private func keyboardFrameWillChange(_ notification: Notification) {
        var overlap: CGFloat = 0
        if notification.name != UIResponder.keyboardWillHideNotification,
           let screen = view.window?.windowScene?.screen,
           let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        {
            let covered = view.bounds.intersection(view.convert(endFrame, from: screen.coordinateSpace))
            overlap = covered.isNull ? 0 : covered.height
        }
        guard overlap != keyboardOverlap else { return }
        keyboardOverlap = overlap
        updateBottomInset()
        guard overlap > 0, let responder = firstResponder(in: scrollView) else { return }
        scrollView.layoutIfNeeded()
        let inset = scrollView.adjustedContentInset
        var target = responder.convert(responder.bounds, to: scrollView)
        target.size.height = min(target.height, max(scrollView.bounds.height - inset.top - inset.bottom, 0))
        scrollView.scrollRectToVisible(target, animated: true)
    }

    private func firstResponder(in view: UIView) -> UIView? {
        view.isFirstResponder ? view : view.subviews.lazy.compactMap(firstResponder(in:)).first
    }

    open func setupContentViews() {}
}

open class SeparatorView: UIView {
    public static let color: UIColor = .gray.withAlphaComponent(0.1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Self.color
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable) public required init?(coder _: NSCoder) { fatalError() }
}

@usableFromInline
let defaultMargin = UIEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

class AutoLayoutMarginView: UIView {
    var viewInsets: UIEdgeInsets {
        didSet { view.snp.updateConstraints { $0.edges.equalToSuperview().inset(viewInsets) } }
    }

    var view: UIView { subviews.first! }

    init(_ view: UIView, insets: UIEdgeInsets = defaultMargin) {
        viewInsets = insets
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        view.snp.makeConstraints { $0.edges.equalToSuperview().inset(insets) }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
}

extension UIStackView {
    @discardableResult
    func addArrangedSubviewWithMargin(_ view: UIView, adjustMargin: (inout UIEdgeInsets) -> Void = { _ in }) -> UIView {
        var margin = defaultMargin
        adjustMargin(&margin)
        let wrapped = AutoLayoutMarginView(view, insets: margin)
        addArrangedSubview(wrapped)
        return wrapped
    }
}

class SafeInputView: UIView {
    var contentView = UIView()

    init() {
        super.init(frame: .zero)
        addSubview(contentView)
        contentView.snp.makeConstraints { make in
            #if targetEnvironment(macCatalyst)
                make.left.right.equalTo(safeAreaLayoutGuide)
                make.top.equalToSuperview()
            #else
                make.left.top.right.equalTo(safeAreaLayoutGuide)
            #endif
            make.bottom.equalTo(keyboardLayoutGuide.snp.top)
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
}
