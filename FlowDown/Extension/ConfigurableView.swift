import ConfigurableKit
import UIKit

class ConfigurableInfoView: ConfigurableView {
    var valueLabel: EasyHitButton { contentView as! EasyHitButton }
    private(set) var value = ""
    private var onTapBlock: ((ConfigurableInfoView) -> Void)?

    /// Priorities that keep the value on one line beside the title: the title keeps its
    /// full width, the value gives way to the title, and the explanation wraps around the value.
    static let titleCompressionResistance = UILayoutPriority.defaultHigh + 1
    static let valueCompressionResistance = UILayoutPriority.defaultHigh
    static let descriptionCompressionResistance = UILayoutPriority.defaultHigh - 1

    override init() {
        super.init()
        // The value never wraps and never moves under the title. A long value is cut in the
        // middle and stays readable in full by tapping it (edit alert, menu, or showFullValue()).
        valuePlacement = .trailing
        valueLabel.titleLabel?.with {
            $0.font = .preferredFont(forTextStyle: .subheadline)
            $0.numberOfLines = 1
            $0.lineBreakMode = .byTruncatingMiddle
            $0.textAlignment = .right
        }
        valueLabel.contentHorizontalAlignment = .right
        valueLabel.addTarget(self, action: #selector(tapped), for: .touchUpInside)
        valueLabel.snp.makeConstraints { make in
            make.width.lessThanOrEqualTo(self.snp.width).dividedBy(2)
            make.edges.equalToSuperview()
        }
        titleLabel.setContentCompressionResistancePriority(Self.titleCompressionResistance, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(Self.valueCompressionResistance, for: .horizontal)
        descriptionLabel.setContentCompressionResistancePriority(Self.descriptionCompressionResistance, for: .horizontal)
    }

    func configure(value: String, isDestructive: Bool = false) {
        self.value = value
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        paragraph.alignment = .right
        valueLabel.setAttributedTitle(NSAttributedString(string: value, attributes: [
            .foregroundColor: isDestructive ? .red : UIColor.accent,
            .font: UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .paragraphStyle: paragraph,
        ]), for: .normal)
    }

    /// Whether the value is cut off on its one line.
    var isValueTruncated: Bool {
        guard let label = valueLabel.titleLabel, let text = label.attributedText, text.length > 0, label.bounds.width > 0 else { return false }
        return ceil(text.size().width) > label.bounds.width + 0.5
    }

    @discardableResult
    func setTapBlock(_ block: @escaping (ConfigurableInfoView) -> Void) -> Self {
        onTapBlock = block
        return self
    }

    @objc private func tapped() {
        if let onTapBlock { onTapBlock(self) } else if !valueLabel.showsMenuAsPrimaryAction, isValueTruncated { showFullValue() }
    }

    /// Shows a cut-off value in full for rows that have no action of their own.
    private func showFullValue() {
        let title = titleLabel.text ?? ""
        parentViewController?.presentSettingAlert(title: "\(title)", message: "\(value)", allowSimpleDispose: true)
    }

    override class func createContentView() -> UIView { EasyHitButton() }

    func use(menu: @escaping () -> [UIMenuElement]) {
        valueLabel.removeTarget(self, action: #selector(tapped), for: .touchUpInside)
        valueLabel.showsMenuAsPrimaryAction = true
        valueLabel.menu = .init(children: [UIDeferredMenuElement.uncached { completion in completion(menu()) }])
    }
}

class ConfigurableToggleActionView: ConfigurableView {
    var switchView: UISwitch { contentView as! UISwitch }
    var actionBlock: (Bool) -> Void = { _ in }
    var boolValue = false { didSet { if switchView.isOn != boolValue { switchView.setOn(boolValue, animated: false) } } }

    override init() {
        super.init()
        switchView.onTintColor = .accent
        switchView.addTarget(self, action: #selector(valueChanged), for: .valueChanged)
    }

    override open class func createContentView() -> UIView { UISwitch() }

    @objc open func valueChanged() {
        let newValue = switchView.isOn
        guard boolValue != newValue else { return }
        boolValue = newValue
        actionBlock(boolValue)
    }
}
