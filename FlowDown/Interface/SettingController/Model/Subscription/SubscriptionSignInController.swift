import ConfigurableKit
import UIKit

final class SubscriptionSignInController: SettingPageController, UITextFieldDelegate {
    private let provider: SubscriptionProvider
    private var signingIn: Task<Void, Never>?
    private var appliedActionBarInset: CGFloat = 0

    private(set) var selectedRegion: SubscriptionRegion = .defaultRegion
    private(set) weak var regionRow: ConfigurableInfoView?
    private(set) weak var consoleRow: ConfigurableActionView?
    private(set) var tokenTextField: UITextField?
    private(set) lazy var actionBar = WelcomeActionBar(title: "") { [weak self] in self?.submit() }

    init(provider: SubscriptionProvider) {
        self.provider = provider
        super.init(title: "\(provider.title)")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Replace StackScrollController's default 32pt bottom padding with exact actionBar clearance,
        // preserving its delta-based keyboard inset adjustments.
        scrollView.contentInset.bottom = max(0, scrollView.contentInset.bottom - 32)
        view.addSubview(actionBar)
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
        configureButton()
    }

    override func setupContentViews() {
        super.setupContentViews()
        addRow(SettingController.SettingContent.SettingHeaderView().with { header in
            header.iconImageView.image = nil
            header.label.text = String(localized: provider.page.signInTitle)
            header.descriptionLabel.text = String(localized: provider.page.signInSummary)
            let logo = UIImageView(image: provider.page.icon).with {
                $0.tintColor = .label
                $0.contentMode = .scaleAspectFit
            }
            header.iconImageView.addSubview(logo)
            logo.snp.makeConstraints { make in
                make.center.equalToSuperview()
                make.width.height.equalTo(40)
            }
        })
        if provider.supportsRegionSelection {
            regionRow = addInfoRow(
                icon: "globe",
                title: "Region",
                description: "\(provider.regionHostLabel(for: selectedRegion))",
                value: selectedRegion.localizedTitle,
                menu: { [weak self] _ in
                    guard let self else { return [] }
                    return SubscriptionRegion.allCases.map { region in
                        UIAction(
                            title: region.localizedTitle,
                            subtitle: self.provider.regionHostLabel(for: region),
                            state: region == self.selectedRegion ? .on : .off,
                        ) { [weak self] _ in
                            self?.selectRegion(region)
                        }
                    }
                },
            )
        }
        if provider.isTokenSignIn {
            let inputRow = SubscriptionTokenInputRow()
            inputRow.textField.delegate = self
            inputRow.textField.addTarget(self, action: #selector(tokenTextDidChange), for: .editingChanged)
            tokenTextField = inputRow.textField
            addRow(inputRow)

            consoleRow = addActionRow(
                icon: "arrow.up.right.square",
                title: "Get Authorization Token",
                description: "\(provider.consoleHostDisplay(region: selectedRegion))",
            ) { [weak self] controller in
                guard let self else { return }
                Indicator.present(provider.consoleURL(region: selectedRegion), referencedView: controller.view)
            }
        }
        for point in provider.page.signInPoints {
            addTextRow(icon: point.icon, title: point.title, description: point.description)
        }
    }

    func selectRegion(_ region: SubscriptionRegion) {
        selectedRegion = region
        regionRow?.configure(value: region.localizedTitle)
        regionRow?.configure(description: "\(provider.regionHostLabel(for: region))")
        consoleRow?.configure(description: "\(provider.consoleHostDisplay(region: region))")
    }

    var consoleURL: URL {
        provider.consoleURL(region: provider.supportsRegionSelection ? selectedRegion : nil)
    }

    private func configureButton() {
        let button = actionBar.primaryButton
        switch provider.page.signInButton {
        case let .branded(title):
            button.configuration?.title = title
            button.configuration?.image = provider.page.icon
            button.configuration?.imagePadding = 8
            button.configuration?.baseBackgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .white : .black }
            button.configuration?.baseForegroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
        case let .plain(title):
            button.configuration?.title = String(localized: title)
        }
        updatePrimaryButtonState()
    }

    @objc private func tokenTextDidChange() {
        updatePrimaryButtonState()
    }

    private func updatePrimaryButtonState() {
        guard provider.isTokenSignIn else { return }
        let hasToken = !(tokenTextField?.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        actionBar.primaryButton.isEnabled = hasToken && signingIn == nil
    }

    /// The bar covers the end of the page, which scrolls only as far as its rows need.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.layoutIfNeeded()
        let covered = max(0, actionBar.frame.height - view.safeAreaInsets.bottom)
        let target = max(0, stackView.frame.maxY + covered - contentView.frame.height)
        let delta = target - appliedActionBarInset
        if delta != 0 {
            appliedActionBarInset = target
            scrollView.contentInset.bottom += delta
            scrollView.verticalScrollIndicatorInsets.bottom += delta
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { signingIn?.cancel() }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        if actionBar.primaryButton.isEnabled {
            submit()
        }
        return true
    }

    private func submit() {
        if provider.isTokenSignIn {
            submitToken()
        } else {
            signInWithBrowser()
        }
    }

    private func signInWithBrowser() {
        guard signingIn == nil else { return }
        actionBar.primaryButton.configuration?.showsActivityIndicator = true
        let region: SubscriptionRegion? = provider.supportsRegionSelection ? selectedRegion : nil
        signingIn = Task { [weak self, provider] in
            guard let self else { return }
            let result = await SubscriptionAccountSource.shared.signIn(
                to: provider,
                region: region,
                isAccountPageNext: true,
                from: self,
            )
            signingIn = nil
            actionBar.primaryButton.configuration?.showsActivityIndicator = false
            guard let result, let navigationController else { return }
            let account = SubscriptionAccountController(accountID: result.accountID, announcesPlan: result.isFirst && provider.announcesPlanOnFirstSignIn)
            navigationController.setViewControllers(navigationController.viewControllers.filter { $0 !== self } + [account], animated: true)
        }
    }

    private func submitToken() {
        guard signingIn == nil else { return }
        let trimmed = tokenTextField?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return }
        view.endEditing(true)
        tokenTextField?.isEnabled = false
        actionBar.primaryButton.configuration?.showsActivityIndicator = true
        let region: SubscriptionRegion? = provider.supportsRegionSelection ? selectedRegion : nil
        signingIn = Task { [weak self, provider] in
            guard let self else { return }
            defer {
                self.signingIn = nil
                self.tokenTextField?.isEnabled = true
                self.actionBar.primaryButton.configuration?.showsActivityIndicator = false
                self.updatePrimaryButtonState()
            }
            do {
                let result = try await SubscriptionAccountSource.shared.connectToken(to: provider, token: trimmed, region: region)
                guard let navigationController else { return }
                let account = SubscriptionAccountController(accountID: result.accountID, announcesPlan: false)
                navigationController.setViewControllers(navigationController.viewControllers.filter { $0 !== self } + [account], animated: true)
            } catch SubscriptionError.cancelled {
                return
            } catch is CancellationError {
                return
            } catch {
                presentSettingAlert(title: "Connection Failed", message: "\(error.localizedDescription)", allowSimpleDispose: true)
            }
        }
        updatePrimaryButtonState()
    }
}

private final class SubscriptionTokenInputRow: UIView {
    let textField = UITextField().with {
        $0.isSecureTextEntry = true
        $0.autocorrectionType = .no
        $0.autocapitalizationType = .none
        $0.spellCheckingType = .no
        $0.smartDashesType = .no
        $0.smartQuotesType = .no
        $0.clearButtonMode = .whileEditing
        $0.returnKeyType = .continue
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .label
        $0.placeholder = String(localized: "Authorization Token")
        $0.accessibilityLabel = String(localized: "Authorization Token")
    }

    override init(frame: CGRect) {
        super.init(frame: frame)

        let iconView = UIImageView(image: UIImage(systemName: "key.horizontal")).with {
            $0.tintColor = .label
            $0.contentMode = .scaleAspectFit
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.snp.makeConstraints { make in
                make.width.height.equalTo(20)
            }
        }
        let titleLabel = UILabel().with {
            $0.text = String(localized: "Authorization Token")
            $0.font = .preferredFont(forTextStyle: .subheadline).bold
            $0.textColor = .label
            $0.adjustsFontForContentSizeCategory = true
            $0.numberOfLines = 0
        }
        let headerStack = UIStackView(arrangedSubviews: [iconView, titleLabel]).with {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = 10
        }

        let fieldContainer = UIControl().with {
            $0.backgroundColor = .secondarySystemFill
            $0.layer.cornerRadius = 10
            $0.layer.cornerCurve = .continuous
            $0.addAction(UIAction { [weak textField] _ in
                textField?.becomeFirstResponder()
            }, for: .touchUpInside)
        }
        fieldContainer.addSubview(textField)
        textField.snp.makeConstraints { make in
            make.horizontalEdges.equalToSuperview().inset(12)
            make.verticalEdges.equalToSuperview().inset(10)
            make.height.greaterThanOrEqualTo(24)
        }

        let stack = UIStackView(arrangedSubviews: [headerStack, fieldContainer]).with {
            $0.axis = .vertical
            $0.spacing = 10
        }
        addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }
}
