import Combine
import GlyphixTextFx
import Storage
import UIKit

class BrandingLabel: GlyphixTextLabel {
    nonisolated static var brandingName: String {
        String(localized: "FlowDown", comment: "The product name: 浮望 in zh-Hans and zh-Hant, FlowDown in every other language.")
    }

    nonisolated static let retiredBrandingTextKey = "BrandingLabel.Text"
    nonisolated static func removeRetiredBrandingText(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: retiredBrandingTextKey)
    }

    init() {
        super.init(frame: .zero)
        textColor = .label
        font = .systemFont(ofSize: UIFont.labelFontSize, weight: .semibold)
        isBlurEffectEnabled = true
        countsDown = true
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        updateBrandingLabel()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func updateBrandingLabel() {
        text = BrandingLabel.brandingName
        sizeToFit()
    }
}

class ImageCircleButton: UIView {
    enum DistinctStyle { case none, border }

    let imageView = UIImageView()
    var actionBlock: () -> Void = {}

    init(name: String, distinctStyle: DistinctStyle = .none, inset: CGFloat = 10) {
        super.init(frame: .zero)
        if distinctStyle == .border {
            layer.borderWidth = 2
            layer.borderColor = UIColor.gray.withAlphaComponent(0.1).cgColor
            backgroundColor = .background
        }
        imageView.contentMode = .scaleAspectFit
        imageView.tintColor = .label
        imageView.image = UIImage(named: name) ?? UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
        addSubview(imageView)
        imageView.snp.makeConstraints { $0.edges.equalToSuperview().inset(inset) }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismiss)))
        isUserInteractionEnabled = true
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    @objc private func dismiss() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        puddingAnimate()
        actionBlock()
    }
}

class NewChatButton: UIButton {
    weak var delegate: Delegate?
    private var cancellables: Set<AnyCancellable> = []

    init() {
        super.init(frame: .zero)
        #if targetEnvironment(macCatalyst)
            setImage(UIImage(systemName: "plus"), for: .normal)
            imageView?.contentMode = .scaleAspectFit
        #else
            setImage(UIImage(systemName: "plus", withConfiguration: FloatingChrome.iconConfiguration), for: .normal)
            imageView?.contentMode = .center
        #endif
        tintColor = .label
        updateMenu()
        ChatTemplateManager.shared.$templates
            .delay(for: .seconds(0.1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenu() }
            .store(in: &cancellables)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private func updateMenu() {
        let templates = ChatTemplateManager.shared.templates
        removeTarget(nil, action: nil, for: .touchUpInside)
        showsMenuAsPrimaryAction = !templates.isEmpty
        if templates.isEmpty {
            addTarget(self, action: #selector(createNewConversation), for: .touchUpInside)
            menu = nil
        } else {
            menu = UIMenu(children: buildMenu(templates: templates.values))
        }
    }

    @objc private func createNewConversation() {
        delegate?.newChatDidCreated(ConversationManager.shared.createNewConversation().id)
    }

    private func buildMenu(templates: some Sequence<ChatTemplate>) -> [UIMenuElement] {
        let newEmpty = UIAction(title: String(localized: "New Conversation"), image: UIImage(systemName: "plus")) { [weak self] _ in self?.createNewConversation() }
        let side = UIFont.preferredFont(forTextStyle: .body).pointSize
        let actions = templates.map { template in
            let image = UIImage(data: template.avatar).map { original in
                let ratio = original.size.width / original.size.height
                let size = ratio > 1 ? CGSize(width: side, height: side / ratio) : CGSize(width: side * ratio, height: side)
                return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
                    original.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
                }
            }
            return UIAction(title: template.name, image: image) { [weak self] _ in
                self?.delegate?.newChatDidCreated(ChatTemplateManager.shared.createConversationFromTemplate(template))
            }
        }
        return [newEmpty, UIMenu(title: String(localized: "Choose Template"), image: UIImage(systemName: "folder"), options: [.displayInline], children: actions)]
    }
}

class SearchControllerOpenButton: UIButton {
    weak var delegate: Delegate?

    init() {
        super.init(frame: .zero)
        configureSidebarSymbol("magnifyingglass", action: #selector(didTap))
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    @objc func didTap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        delegate?.searchButtonDidTap()
    }
}

class SettingButton: UIButton {
    init() {
        super.init(frame: .zero)
        configureSidebarSymbol("gear", action: #selector(buttonAction))
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    @objc func buttonAction() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        parentViewController?.present(SettingController(), animated: true)
    }
}

extension NewChatButton {
    protocol Delegate: AnyObject { func newChatDidCreated(_ identifier: Conversation.ID) }
}

extension SearchControllerOpenButton {
    protocol Delegate: AnyObject { func searchButtonDidTap() }
}

private extension UIButton {
    func configureSidebarSymbol(_ systemName: String, action: Selector) {
        setImage(UIImage(systemName: systemName), for: .normal)
        tintColor = .label
        imageView?.contentMode = .scaleAspectFit
        addTarget(self, action: action, for: .touchUpInside)
    }
}
