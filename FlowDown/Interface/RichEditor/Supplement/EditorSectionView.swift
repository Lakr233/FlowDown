import Combine
import UIKit

extension UIView {
    func ancestor<T: UIView>(of _: T.Type = T.self) -> T? {
        var current = superview
        while let view = current {
            if let match = view as? T { return match }
            current = view.superview
        }
        return nil
    }
}

class EditorSectionView: UIView {
    let heightPublisher = CurrentValueSubject<CGFloat, Never>(0)
    var cancellables: Set<AnyCancellable> = []
    var horizontalAdjustment: CGFloat = 0 { didSet { setNeedsLayout() } }

    required init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        initializeViews()
        for case let section as EditorSectionView in subviews {
            section.heightPublisher.removeDuplicates().ensureMainThread()
                .sink { [weak self] _ in self?.subviewHeightDidChanged() }
                .store(in: &cancellables)
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func initializeViews() { setNeedsLayout() }

    func subviewHeightDidChanged() {
        setNeedsLayout()
        layoutIfNeeded()
    }
}

class IconButton: UIView {
    let imageView = UIImageView()
    var tapAction: () -> Void = {}

    var isEnabled = true {
        didSet {
            guard oldValue != isEnabled else { return }
            imageView.tintColor = isEnabled ? .label : .tertiaryLabel
            if isEnabled { accessibilityTraits.remove(.notEnabled) } else { accessibilityTraits.insert(.notEnabled) }
        }
    }

    required init() {
        super.init(frame: .zero)
        imageView.tintColor = .label
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(buttonAction)))
        isUserInteractionEnabled = true
        accessibilityTraits = .button
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    required convenience init(icon: String) {
        self.init()
        change(icon: icon, animated: false)
    }

    func change(icon: String, animated: Bool = true) {
        let apply = { self.imageView.image = UIImage(named: icon)?.withRenderingMode(.alwaysTemplate) }
        if animated {
            UIView.transition(with: imageView, duration: 0.3, options: .transitionCrossDissolve, animations: apply)
        } else {
            apply()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds.insetBy(dx: 2, dy: 2)
    }

    @objc private func buttonAction() {
        guard isEnabled, !isHidden, alpha > 0 else { return }
        puddingAnimate()
        tapAction()
    }
}

class BlockButton: UIButton {
    let borderView = UIView()
    let iconView = UIImageView()
    let textLabel = UILabel()
    override var titleLabel: UILabel? {
        get { nil }
        set { assertionFailure() }
    }

    var actionBlock: () -> Void = {}
    var onValueChanged: () -> Void = {}
    private let isToggle: Bool

    private let spacing: CGFloat = 8
    private let inset: CGFloat = 8
    private let iconSize: CGFloat = 16

    var strikeThrough = false { didSet { updateStrikes() } }
    var isOn = false {
        didSet {
            applyAppearance()
            if isOn != oldValue { onValueChanged() }
        }
    }

    init(text: String, icon: String?, isToggle: Bool = false) {
        self.isToggle = isToggle
        super.init(frame: .zero)
        [borderView, iconView, textLabel].forEach(addSubview)
        if let icon { iconView.image = UIImage(named: icon)?.withRenderingMode(.alwaysTemplate) }
        iconView.contentMode = .scaleAspectFit
        textLabel.text = text
        textLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        textLabel.textAlignment = .center
        borderView.layer.borderWidth = 1
        borderView.layer.cornerRadius = 8
        borderView.layer.cornerCurve = .continuous
        applyAppearance()
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(onTapped)))
        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (button: BlockButton, _: UITraitCollection) in button.applyAppearance() }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: ceil(inset * 2 + iconSize + spacing + textLabel.intrinsicContentSize.width), height: ceil(max(iconSize, textLabel.intrinsicContentSize.height) + inset * 2))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        borderView.frame = bounds
        iconView.frame = CGRect(x: inset, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        textLabel.frame = CGRect(x: iconView.frame.maxX + spacing, y: inset, width: bounds.width - iconView.frame.maxX - spacing - inset, height: bounds.height - inset * 2)
    }

    @objc private func onTapped() {
        guard !showsMenuAsPrimaryAction else { return }
        logger.infoFile("BlockButton tapped: \(textLabel.text ?? "")")
        puddingAnimate()
        if isToggle { isOn.toggle() }
        actionBlock()
    }

    private func applyAppearance() {
        borderView.backgroundColor = isOn ? .accent : .clear
        borderView.layer.borderColor = (isOn ? UIColor.accent : UIColor.label.withAlphaComponent(0.1)).cgColor
        iconView.tintColor = isOn ? .white : .label
        textLabel.textColor = isOn ? .white : .label
        updateStrikes()
    }

    private func updateStrikes() {
        let attributed = (textLabel.attributedText?.mutableCopy() as? NSMutableAttributedString) ?? NSMutableAttributedString(string: textLabel.text ?? "")
        attributed.addAttribute(.strikethroughStyle, value: strikeThrough ? 1 : 0, range: NSRange(location: 0, length: attributed.length))
        textLabel.attributedText = attributed
    }
}

class TextMeasurementHelper {
    static let shared = TextMeasurementHelper()

    private let textStorage = NSTextStorage()
    private let textContainer = NSTextContainer(size: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
    private let layoutManager = NSLayoutManager()
    private let lock = NSLock()

    init() {
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        textContainer.lineFragmentPadding = 0
    }

    func measureSize(of attributedString: NSAttributedString, usingWidth width: CGFloat, lineLimit: Int = 0, lineBreakMode: NSLineBreakMode = .byTruncatingTail) -> CGSize {
        lock.lock()
        defer { lock.unlock() }
        textContainer.size = CGSize(width: width, height: .infinity)
        textContainer.maximumNumberOfLines = lineLimit
        textContainer.lineBreakMode = lineBreakMode
        textStorage.setAttributedString(attributedString)
        let size = layoutManager.usedRect(for: textContainer).size
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }
}
