import Combine
import Storage
import UIKit

class BrandingLabel: AnimatedTextLabel {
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
    private lazy var menuHost: MenuHost = MenuHost.makeConversationHost(
        viewControllerProvider: { [weak self] in self?.parentViewController },
        place: MenuPlace(screen: .sidebarBar),
        anchorViewProvider: { [weak self] in self },
        onCreateNewChat: { [weak self] in self?.createNewConversation() },
        onSelectConversation: { [weak self] id in self?.delegate?.newChatDidCreated(id) },
    )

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
        accessibilityLabel = String(localized: "New Chat")
        updateMenu()
        ChatTemplateManager.shared.$templates
            .delay(for: .seconds(0.1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenu() }
            .store(in: &cancellables)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func updateMenu() {
        let hasTemplates = !ChatTemplateManager.shared.templates.isEmpty
        menuHost.attachNewChatButtonMenu(
            to: self,
            hasTemplates: hasTemplates,
            primaryTapTarget: self,
            primaryTapAction: #selector(createNewConversation),
        )
    }

    @objc private func createNewConversation() {
        delegate?.newChatDidCreated(ConversationManager.shared.createNewConversation().id)
    }
}

class SearchControllerOpenButton: UIButton {
    weak var delegate: Delegate?

    init() {
        super.init(frame: .zero)
        configureSidebarSymbol("magnifyingglass", action: #selector(didTap))
        accessibilityLabel = String(localized: "Search Conversations")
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
        accessibilityLabel = String(localized: "Settings")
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
