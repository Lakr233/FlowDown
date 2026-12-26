import UIKit

final class SubscriptionSignInController: SettingPageController {
    private let provider: SubscriptionProvider
    private var signingIn: Task<Void, Never>?
    private lazy var actionBar = WelcomeActionBar(title: "") { [weak self] in self?.signIn() }

    init(provider: SubscriptionProvider) {
        self.provider = provider
        super.init(title: "\(provider.name)")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(actionBar)
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
        configureButton()
    }

    override func setupContentViews() {
        super.setupContentViews()
        addRow(SettingController.SettingContent.SettingHeaderView().with { header in
            header.iconImageView.image = nil
            header.label.text = String(localized: provider.signInTitle)
            header.descriptionLabel.text = String(localized: provider.signInSummary)
            let logo = UIImageView(image: provider.icon).with { $0.tintColor = .label }
            header.iconImageView.addSubview(logo)
            logo.snp.makeConstraints { make in
                make.center.equalToSuperview()
                make.width.height.equalTo(40)
            }
        })
        for point in provider.signInPoints { addTextRow(icon: point.icon, title: point.title, description: point.description) }
    }

    private func configureButton() {
        let button = actionBar.primaryButton
        switch provider.signInButton {
        case let .branded(title):
            button.configuration?.title = title
            button.configuration?.image = provider.icon
            button.configuration?.imagePadding = 8
            button.configuration?.baseBackgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .white : .black }
            button.configuration?.baseForegroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
        case let .plain(title):
            button.configuration?.title = String(localized: title)
        }
    }

    /// The bar covers the end of the page, which scrolls only as far as its rows need.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.layoutIfNeeded()
        let covered = actionBar.frame.height - view.safeAreaInsets.bottom
        scrollView.contentInset.bottom = max(0, stackView.frame.maxY + covered - contentView.frame.height)
        scrollView.verticalScrollIndicatorInsets.bottom = covered
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { signingIn?.cancel() }
    }

    private func signIn() {
        guard signingIn == nil else { return }
        actionBar.primaryButton.configuration?.showsActivityIndicator = true
        signingIn = Task { [weak self, provider] in
            guard let self else { return }
            let result = await SubscriptionAccounts.signIn(to: provider, from: self)
            signingIn = nil
            actionBar.primaryButton.configuration?.showsActivityIndicator = false
            guard let result, let navigationController else { return }
            let account = SubscriptionAccountController(accountID: result.accountID, announcesPlan: result.isFirst)
            navigationController.setViewControllers(navigationController.viewControllers.filter { $0 !== self } + [account], animated: true)
        }
    }
}
