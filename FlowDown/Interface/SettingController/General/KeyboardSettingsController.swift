#if !targetEnvironment(macCatalyst)
    import AlertController
    import Combine
    import ConfigurableKit
    import SnapKit
    import Storage
    import UIKit

    extension SettingController.SettingContent {
        /// Settings > General > Keyboard (strictly 2 sections: Keyboard Status and Voice Subscription).
        final class KeyboardSettingsController: SettingPageController {
            private var cancellables: Set<AnyCancellable> = []
            private var darwinObserver: FileProviderDarwinNotify.Observer?

            init() {
                super.init(title: "Keyboard")
            }

            override func viewDidLoad() {
                super.viewDidLoad()

                SubscriptionAccountSource.shared.accounts
                    .dropFirst()
                    .ensureMainThread()
                    .sink { [weak self] _ in self?.refreshUI() }
                    .store(in: &cancellables)

                NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
                    .ensureMainThread()
                    .sink { [weak self] _ in self?.refreshUI() }
                    .store(in: &cancellables)

                darwinObserver = FileProviderDarwinNotify.Observer(name: AppGroup.keyboardSettingsDidChangeNotification) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.refreshUI()
                    }
                }
            }

            override func viewWillAppear(_ animated: Bool) {
                super.viewWillAppear(animated)
                refreshUI()
            }

            override func setupContentViews() {
                super.setupContentViews()

                let status = KeyboardSetupStatus.current()
                let accounts = eligibleSignedInAccounts()
                let selectedID = KeyboardPreferences.selectedAccountID()
                let activeAccountID = accounts.first(where: { $0.accountID.caseInsensitiveCompare(selectedID ?? "") == .orderedSame })?.accountID

                // Section 1: Keyboard Status
                addHeader("Keyboard Status")
                addRow(KeyboardStatusRowView(status: status) { [weak self] in
                    self?.navigationController?.pushViewController(KeyboardSetupGuideController(), animated: true)
                })

                // Section 2: Voice Subscription
                addHeader("Voice Subscription")

                addRow(KeyboardSubscriptionRadioRowView(
                    iconName: "mic",
                    title: String(localized: "System Voice Only"),
                    accountTag: String(localized: "On-Device Offline"),
                    explain: String(localized: "Runs completely on this device and works offline. Voice data never leaves your device."),
                    isSelected: activeAccountID == nil,
                ) { [weak self] in
                    self?.selectSystemVoice()
                })

                for account in accounts {
                    let isSelected = activeAccountID?.caseInsensitiveCompare(account.accountID) == .orderedSame
                    let explain: String = if account.processingMode == .nativeAudio {
                        String(localized: "Sends recorded audio directly to a fast multimodal model to transcribe and polish in one step.")
                    } else {
                        String(localized: "Uses live on-device dictation and automatically polishes punctuation and spoken phrasing with the fastest model.")
                    }
                    let accountTag = account.displayName == account.provider.title ? account.accountLabel : ""
                    addRow(KeyboardSubscriptionRadioRowView(
                        iconName: "sparkles",
                        title: account.displayName,
                        accountTag: accountTag,
                        explain: explain,
                        isSelected: isSelected,
                    ) { [weak self] in
                        self?.requestSelectSubscription(account)
                    })
                }

                addRow(KeyboardManageSubscriptionsRowView { [weak self] in
                    self?.openSubscriptionsManagement()
                })

                addFooter("Speech recognition and polishing models are chosen automatically for low latency. Audio or draft text is sent to your chosen provider only when you stop speaking. If offline or over quota, on-device recognition text is always preserved.")
            }

            // MARK: - Actions

            private func eligibleSignedInAccounts() -> [KeyboardSubscriptionAccount] {
                let rawFiles = SubscriptionAccountStore.shared.accounts.value
                var signedInFiles: [(file: ManagedModelFile, provider: KeyboardSubscriptionProvider)] = []
                for file in rawFiles {
                    guard let provider = KeyboardSubscriptionProvider(rawValue: file.provider) else { continue }
                    guard SubscriptionSessions.shared.state(for: file.objectId) == .signedIn else { continue }
                    signedInFiles.append((file, provider))
                }
                let eligibleFiles = signedInFiles.map(\.file)
                return signedInFiles.map { item in
                    let hostLabel = KeyboardSubscriptionScanner.hostLabel(for: item.file, among: eligibleFiles, provider: item.provider)
                    let subtitle = KeyboardSubscriptionScanner.accountSubtitle(for: item.file, provider: item.provider)
                    let mode = KeyboardModelRouter.preferredProcessingMode(for: item.provider, models: item.file.models)
                    return KeyboardSubscriptionAccount(
                        accountID: item.file.objectId,
                        provider: item.provider,
                        displayName: hostLabel,
                        accountLabel: subtitle,
                        region: item.file.account.region,
                        models: item.file.models,
                        processingMode: mode,
                    )
                }
            }

            private func selectSystemVoice() {
                KeyboardPreferences.setSelectedAccountID(nil)
                refreshUI()
            }

            private func requestSelectSubscription(_ account: KeyboardSubscriptionAccount) {
                if KeyboardPreferences.hasAcceptedCloudDisclosure() {
                    KeyboardPreferences.setSelectedAccountID(account.accountID)
                    refreshUI()
                    return
                }

                let providerName = account.provider.title
                let alert = AlertViewController(
                    title: "Send Speech Data to \(providerName)",
                    message: "When you finish speaking, your recorded audio or draft transcript will be sent to \(providerName) to polish the text. Switch back to System Voice Only at any time to keep everything on device.",
                ) { context in
                    context.addAction(title: "Cancel") {
                        context.dispose()
                    }
                    context.addAction(title: "Continue", attribute: .accent) {
                        context.dispose {
                            KeyboardPreferences.setCloudDisclosureAccepted(true)
                            KeyboardPreferences.setSelectedAccountID(account.accountID)
                            self.refreshUI()
                        }
                    }
                }
                presentOnTop(alert, animated: true)
            }

            private func openSubscriptionsManagement() {
                if let settings = FlowDownLinkRouter.existingSettingController(from: self) {
                    settings.navigate(to: .modelManagement, animated: true)
                } else {
                    navigationController?.pushViewController(SettingController.SettingContent.ModelController(), animated: true)
                }
            }
        }
    }

    // MARK: - Settings Rows

    private final class KeyboardStatusRowView: UIControl {
        private let onTap: () -> Void

        init(status: KeyboardSetupStatus, onTap: @escaping () -> Void) {
            self.onTap = onTap
            super.init(frame: .zero)
            addTarget(self, action: #selector(handleTap), for: .touchUpInside)

            let iconName = status.isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            let iconColor: UIColor = status.isReady ? .accent : .systemOrange

            let iconView = UIImageView(image: UIImage(
                systemName: iconName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium),
            ))
            iconView.tintColor = iconColor
            iconView.contentMode = .scaleAspectFit
            iconView.isUserInteractionEnabled = false

            let titleLabel = UILabel()
            titleLabel.font = .preferredFont(forTextStyle: .body).bold
            titleLabel.textColor = .label
            titleLabel.numberOfLines = 0
            titleLabel.isUserInteractionEnabled = false

            let explainLabel = UILabel()
            explainLabel.font = .preferredFont(forTextStyle: .footnote)
            explainLabel.textColor = .secondaryLabel
            explainLabel.numberOfLines = 0
            explainLabel.isUserInteractionEnabled = false

            let ctaLabel = UILabel()
            ctaLabel.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
            ctaLabel.textColor = KeyboardPalette.accentInk
            ctaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            ctaLabel.setContentHuggingPriority(.required, for: .horizontal)
            ctaLabel.isUserInteractionEnabled = false

            if status.isReady {
                titleLabel.text = String(localized: "FlowDown Keyboard Ready")
                explainLabel.text = String(localized: "FlowDown Keyboard is enabled with Full Access and microphone permission is granted.")
                ctaLabel.attributedText = NSAttributedString(
                    string: String(localized: "View Guide"),
                    attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue],
                )
            } else if !status.isMicrophoneAuthorized {
                titleLabel.text = String(localized: "Microphone Access Needed")
                explainLabel.text = String(localized: "Grant microphone access in FlowDown and enable the keyboard in System Settings to start dictating.")
                ctaLabel.attributedText = NSAttributedString(
                    string: String(localized: "Set Up"),
                    attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue],
                )
            } else if !status.isKeyboardAdded {
                titleLabel.text = String(localized: "Keyboard Not Added Yet")
                explainLabel.text = String(localized: "Add FlowDown in System Settings under Keyboards and enable Allow Full Access.")
                ctaLabel.attributedText = NSAttributedString(
                    string: String(localized: "Set Up"),
                    attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue],
                )
            } else {
                titleLabel.text = String(localized: "Allow Full Access Not Enabled")
                explainLabel.text = String(localized: "Enable Allow Full Access in System Settings to record inline and use your chosen subscription.")
                ctaLabel.attributedText = NSAttributedString(
                    string: String(localized: "Set Up"),
                    attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue],
                )
            }

            let textStack = UIStackView(arrangedSubviews: [titleLabel, explainLabel])
            textStack.axis = .vertical
            textStack.spacing = 4
            textStack.isUserInteractionEnabled = false

            [iconView, textStack, ctaLabel].forEach(addSubview)
            iconView.snp.makeConstraints { make in
                make.leading.equalToSuperview()
                make.top.equalToSuperview().offset(1)
                make.width.height.equalTo(24)
            }
            ctaLabel.snp.makeConstraints { make in
                make.trailing.equalToSuperview()
                make.top.equalToSuperview().offset(2)
            }
            textStack.snp.makeConstraints { make in
                make.leading.equalTo(iconView.snp.trailing).offset(12)
                make.trailing.equalTo(ctaLabel.snp.leading).offset(-10)
                make.top.bottom.equalToSuperview()
            }

            isAccessibilityElement = true
            accessibilityTraits = .button
            accessibilityLabel = [titleLabel.text, explainLabel.text].compactMap { $0 }.joined(separator: ", ")
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        @objc private func handleTap() {
            onTap()
        }
    }

    private final class KeyboardSubscriptionRadioRowView: UIControl {
        private let onTap: () -> Void

        init(
            iconName: String,
            title: String,
            accountTag: String,
            explain: String,
            isSelected: Bool,
            onTap: @escaping () -> Void,
        ) {
            self.onTap = onTap
            super.init(frame: .zero)
            addTarget(self, action: #selector(handleTap), for: .touchUpInside)

            let iconView = UIImageView(image: UIImage(
                systemName: iconName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium),
            ))
            iconView.tintColor = isSelected ? .accent : .label
            iconView.contentMode = .scaleAspectFit
            iconView.isUserInteractionEnabled = false

            let titleLabel = UILabel()
            titleLabel.text = title
            titleLabel.font = .preferredFont(forTextStyle: .body).bold
            titleLabel.textColor = .label
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.isUserInteractionEnabled = false

            let accountLabel = UILabel()
            accountLabel.text = accountTag
            accountLabel.font = .preferredFont(forTextStyle: .footnote)
            accountLabel.textColor = .secondaryLabel
            accountLabel.lineBreakMode = .byTruncatingTail
            accountLabel.isHidden = accountTag.isEmpty
            accountLabel.isUserInteractionEnabled = false

            let titleRow = UIStackView(arrangedSubviews: [titleLabel, accountLabel])
            titleRow.axis = .horizontal
            titleRow.alignment = .firstBaseline
            titleRow.spacing = 8
            titleRow.isUserInteractionEnabled = false
            if !accountTag.isEmpty {
                titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                titleLabel.setContentHuggingPriority(.required, for: .horizontal)
            }

            let explainLabel = UILabel()
            explainLabel.text = explain
            explainLabel.font = .preferredFont(forTextStyle: .footnote)
            explainLabel.textColor = .secondaryLabel
            explainLabel.numberOfLines = 0
            explainLabel.isUserInteractionEnabled = false

            let bodyStack = UIStackView(arrangedSubviews: [titleRow, explainLabel])
            bodyStack.axis = .vertical
            bodyStack.spacing = 4
            bodyStack.isUserInteractionEnabled = false

            let radioCircle = UIView()
            radioCircle.isUserInteractionEnabled = false
            radioCircle.layer.cornerRadius = 11
            radioCircle.layer.borderWidth = 1.5
            if isSelected {
                radioCircle.backgroundColor = .accent
                radioCircle.layer.borderColor = UIColor.accent.cgColor
            } else {
                radioCircle.backgroundColor = .clear
                radioCircle.layer.borderColor = UIColor.tertiaryLabel.cgColor
            }

            let checkImage = UIImageView(image: UIImage(
                systemName: "checkmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold),
            ))
            checkImage.tintColor = .white
            checkImage.isHidden = !isSelected
            checkImage.isUserInteractionEnabled = false
            radioCircle.addSubview(checkImage)
            checkImage.snp.makeConstraints { $0.center.equalToSuperview() }

            [iconView, bodyStack, radioCircle].forEach(addSubview)
            iconView.snp.makeConstraints { make in
                make.leading.equalToSuperview()
                make.top.equalToSuperview().offset(1)
                make.width.height.equalTo(24)
            }
            radioCircle.snp.makeConstraints { make in
                make.trailing.equalToSuperview()
                make.top.equalToSuperview().offset(2)
                make.width.height.equalTo(22)
            }
            bodyStack.snp.makeConstraints { make in
                make.leading.equalTo(iconView.snp.trailing).offset(12)
                make.trailing.equalTo(radioCircle.snp.leading).offset(-12)
                make.top.bottom.equalToSuperview()
            }

            isAccessibilityElement = true
            accessibilityTraits = isSelected ? [.button, .selected] : [.button]
            accessibilityLabel = [title, accountTag, explain].filter { !$0.isEmpty }.joined(separator: ", ")
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        @objc private func handleTap() {
            onTap()
        }
    }

    private final class KeyboardManageSubscriptionsRowView: UIControl {
        private let onTap: () -> Void

        init(onTap: @escaping () -> Void) {
            self.onTap = onTap
            super.init(frame: .zero)
            addTarget(self, action: #selector(handleTap), for: .touchUpInside)

            let iconView = UIImageView(image: UIImage(
                systemName: "person.crop.circle",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium),
            ))
            iconView.tintColor = .label
            iconView.contentMode = .scaleAspectFit
            iconView.isUserInteractionEnabled = false

            let titleLabel = UILabel()
            titleLabel.text = String(localized: "Manage Existing Subscriptions")
            titleLabel.font = .preferredFont(forTextStyle: .body).bold
            titleLabel.textColor = .label
            titleLabel.isUserInteractionEnabled = false

            let explainLabel = UILabel()
            explainLabel.text = String(localized: "Sign in to a subscription or check the status of connected accounts in Model Management.")
            explainLabel.font = .preferredFont(forTextStyle: .footnote)
            explainLabel.textColor = .secondaryLabel
            explainLabel.numberOfLines = 0
            explainLabel.isUserInteractionEnabled = false

            let textStack = UIStackView(arrangedSubviews: [titleLabel, explainLabel])
            textStack.axis = .vertical
            textStack.spacing = 4
            textStack.isUserInteractionEnabled = false

            let chevron = UIImageView(image: UIImage(
                systemName: "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold),
            ))
            chevron.tintColor = .tertiaryLabel
            chevron.isUserInteractionEnabled = false

            [iconView, textStack, chevron].forEach(addSubview)
            iconView.snp.makeConstraints { make in
                make.leading.equalToSuperview()
                make.top.equalToSuperview().offset(1)
                make.width.height.equalTo(24)
            }
            chevron.snp.makeConstraints { make in
                make.trailing.equalToSuperview()
                make.centerY.equalToSuperview()
                make.width.equalTo(10)
            }
            textStack.snp.makeConstraints { make in
                make.leading.equalTo(iconView.snp.trailing).offset(12)
                make.trailing.equalTo(chevron.snp.leading).offset(-10)
                make.top.bottom.equalToSuperview()
            }

            isAccessibilityElement = true
            accessibilityTraits = .button
            accessibilityLabel = titleLabel.text
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        @objc private func handleTap() {
            onTap()
        }
    }
#endif
