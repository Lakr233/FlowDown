// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Ported from Apelin (Interface/Onboarding/WelcomeFlow.swift, WelcomeActionBar.swift,
// WelcomeCautionController.swift; adapted from Irisin's welcome navigation).

import AlertController
import CloudKit
import CoreText
import os
import SnapKit
import Storage
import UIKit

@MainActor
final class WelcomeFlow {
    static let preferredSize = CGSize(width: 520, height: 620)
    static let titleFont: UIFont = .systemFont(ofSize: 32, weight: .bold)
    static var groupedBackground: UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0x11 / 255, green: 0x11 / 255, blue: 0x11 / 255, alpha: 1) : .systemGroupedBackground }
    }

    private weak var navigation: UINavigationController?
    private weak var container: UIViewController?
    private var finished = false
    private var decidingSync = false

    static func present(from presenter: UIViewController) {
        let flow = WelcomeFlow()
        let welcome = WelcomePageViewController { flow.push(WelcomeModelPage(flow: flow)) }
        welcome.navigationItem.largeTitleDisplayMode = .never
        let nav = WelcomeNavigationController(rootViewController: welcome).with {
            $0.isModalInPresentation = true
            $0.navigationBar.prefersLargeTitles = true
            $0.navigationBar.largeTitleTextAttributes = [.font: titleFont]
            $0.view.backgroundColor = .systemBackground
            $0.view.tintColor = .accent
            $0.navigationBar.tintColor = .accent
        }
        flow.navigation = nav
        #if targetEnvironment(macCatalyst)
            let container = AlertBaseController(rootViewController: nav, preferredWidth: preferredSize.width, preferredHeight: preferredSize.height).with {
                $0.shouldDismissWhenTappedAround = false
                $0.shouldDismissWhenEscapeKeyPressed = false
                $0.isModalInPresentation = true
            }
        #else
            let container: UIViewController = nav
            nav.modalTransitionStyle = .coverVertical
            nav.modalPresentationStyle = .formSheet
            nav.pinnedPreferredContentSize = preferredSize
        #endif
        flow.container = container
        presenter.present(container, animated: true)
    }

    /// Tests answer in its place.
    var isSyncOffered: () async -> Bool = { await WelcomeSyncPage.isOffered() }

    /// `bar`: the one that was tapped. Its button is busy until the next page is there.
    func showSync(from bar: WelcomeActionBar? = nil) {
        guard !decidingSync else { return }
        decidingSync = true
        bar?.primaryButton.configuration?.showsActivityIndicator = true
        Task {
            let offered = await isSyncOffered()
            decidingSync = false
            bar?.primaryButton.configuration?.showsActivityIndicator = false
            if offered { push(WelcomeSyncPage(flow: self)) } else { showCaution() }
        }
    }

    func showCaution(replacing page: UIViewController? = nil) { push(WelcomeNoticePage(flow: self), replacing: page) }

    func finish() {
        guard !finished else { return }
        finished = true
        WelcomeExperience.discardBlankPendingCloudModel()
        WelcomeExperience.markPresented()
        container?.dismiss(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func push(_ page: UIViewController, replacing old: UIViewController? = nil) {
        guard let navigation else { return }
        let animated = !UIAccessibility.isReduceMotionEnabled
        // Show the bar before pushing so the next page lays out under it from the start.
        navigation.setNavigationBarHidden(false, animated: animated)
        if let old { navigation.setViewControllers(navigation.viewControllers.filter { $0 !== old } + [page], animated: animated) }
        else { navigation.pushViewController(page, animated: animated) }
    }
}

/// Keeps the title row horizontal on iPhone Duo's outer display, as Settings does.
final class WelcomeNavigationController: UINavigationController {
    #if !targetEnvironment(macCatalyst)
        /// Pins the outer sheet size so navigation bar visibility changes, stacked search bars,
        /// or large titles on pushed pages never resize the sheet mid-transition.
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
    #endif

    #if compiler(>=6.4.2) && !targetEnvironment(macCatalyst)
        @available(iOS 27.1, *)
        override var preferredVerticalBarBehavior: UIVerticalBarBehavior { .disabled }

        @available(iOS 27.1, *)
        override var childForPreferredVerticalBarBehavior: UIViewController? { nil }
    #endif
}

final class WelcomeActionBar: UIView {
    let primaryButton: UIButton
    let secondaryButton: UIButton
    let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))

    private var primaryAction: () -> Void
    private var secondaryAction: () -> Void
    private var singleBottomConstraint: Constraint?
    private var secondaryTopConstraint: Constraint?
    private var secondaryHeightConstraint: Constraint?
    private var secondaryBottomConstraint: Constraint?

    init(
        title: String,
        isPrimaryEnabled: Bool = true,
        secondaryTitle: String? = nil,
        action: @escaping () -> Void,
        secondaryAction: @escaping () -> Void = {},
    ) {
        primaryAction = action
        self.secondaryAction = secondaryAction
        primaryButton = UIButton(type: .system)
        secondaryButton = UIButton(type: .system)
        super.init(frame: .zero)

        let rule = UIView().with { $0.backgroundColor = .separator }
        primaryButton.with {
            $0.layer.cornerRadius = 12
            $0.clipsToBounds = true
            $0.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            $0.addAction(UIAction { [weak self] _ in self?.primaryAction() }, for: .touchUpInside)
        }
        secondaryButton.with {
            $0.addAction(UIAction { [weak self] _ in self?.secondaryAction() }, for: .touchUpInside)
        }
        [blur, rule, primaryButton, secondaryButton].forEach(addSubview)
        blur.snp.makeConstraints { $0.edges.equalToSuperview() }
        rule.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.height.equalTo(0.5)
        }
        #if targetEnvironment(macCatalyst)
            let (topOffset, hInset, singleBottom): (CGFloat, CGFloat, CGFloat) = (16, 16, 16)
            let bottomTarget: ConstraintRelatableTarget = self
        #else
            let (topOffset, hInset, singleBottom): (CGFloat, CGFloat, CGFloat) = (12, 24, 28)
            let bottomTarget: ConstraintRelatableTarget = safeAreaLayoutGuide
        #endif
        primaryButton.snp.makeConstraints { make in
            make.top.equalTo(rule.snp.bottom).offset(topOffset)
            make.leading.trailing.equalToSuperview().inset(hInset)
            make.height.greaterThanOrEqualTo(48)
            singleBottomConstraint = make.bottom.equalTo(bottomTarget).inset(singleBottom).constraint
        }
        secondaryButton.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(hInset)
            secondaryTopConstraint = make.top.equalTo(primaryButton.snp.bottom).offset(4).constraint
            secondaryHeightConstraint = make.height.greaterThanOrEqualTo(44).constraint
            secondaryBottomConstraint = make.bottom.equalTo(bottomTarget).inset(16).constraint
        }
        update(
            title: title,
            isPrimaryEnabled: isPrimaryEnabled,
            secondaryTitle: secondaryTitle,
            action: action,
            secondaryAction: secondaryAction,
        )
    }

    func update(
        title: String,
        isPrimaryEnabled: Bool = true,
        secondaryTitle: String? = nil,
        action: @escaping () -> Void,
        secondaryAction: @escaping () -> Void = {},
    ) {
        primaryAction = action
        self.secondaryAction = secondaryAction

        var primaryConfig = UIButton.Configuration.filled()
        primaryConfig.cornerStyle = .large
        primaryConfig.baseBackgroundColor = .accent
        primaryConfig.baseForegroundColor = .white
        primaryConfig.title = title
        primaryConfig.imagePadding = 8
        primaryConfig.titleTextAttributesTransformer = .init {
            var attrs = $0
            attrs.font = .preferredFont(forTextStyle: .headline)
            return attrs
        }
        primaryButton.configuration = primaryConfig
        primaryButton.isEnabled = isPrimaryEnabled

        if let secondaryTitle {
            var plain = UIButton.Configuration.plain()
            plain.baseForegroundColor = .accent
            plain.title = secondaryTitle
            plain.titleTextAttributesTransformer = .init {
                var attrs = $0
                attrs.font = .preferredFont(forTextStyle: .body)
                return attrs
            }
            secondaryButton.configuration = plain
            secondaryButton.isHidden = false
            singleBottomConstraint?.deactivate()
            secondaryTopConstraint?.activate()
            secondaryHeightConstraint?.activate()
            secondaryBottomConstraint?.activate()
        } else {
            secondaryButton.isHidden = true
            secondaryTopConstraint?.deactivate()
            secondaryHeightConstraint?.deactivate()
            secondaryBottomConstraint?.deactivate()
            singleBottomConstraint?.activate()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }
}

extension UIViewController {
    func installWelcomeScrollPage(body: UIView, actionBar: UIView, insets: UIEdgeInsets? = nil, useSafeAreaOnIOS: Bool = false) {
        let scroll = UIScrollView().with { $0.alwaysBounceVertical = true }
        let content = UIView()
        [scroll, actionBar].forEach(view.addSubview)
        scroll.addSubview(content)
        content.addSubview(body)
        scroll.snp.makeConstraints { make in
            #if targetEnvironment(macCatalyst)
                if useSafeAreaOnIOS { make.edges.equalToSuperview() } else {
                    make.top.leading.trailing.equalToSuperview()
                    make.bottom.equalTo(actionBar.snp.top)
                }
            #else
                if useSafeAreaOnIOS { make.top.leading.trailing.equalTo(view.safeAreaLayoutGuide) } else { make.top.leading.trailing.equalToSuperview() }
                make.bottom.equalTo(actionBar.snp.top)
            #endif
        }
        content.snp.makeConstraints { make in
            make.edges.equalToSuperview()
            make.width.equalTo(scroll)
        }
        body.snp.makeConstraints { make in
            if let insets { make.edges.equalToSuperview().inset(insets) } else {
                make.top.equalToSuperview().inset(16)
                make.bottom.equalToSuperview().inset(24)
                make.leading.trailing.equalTo(view.layoutMarginsGuide)
            }
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
    }
}

final class WelcomeNoticePage: UIViewController {
    /// Sections 15 and 16 of LICENSE, word for word and never translated.
    static let disclaimer = [
        "15. Disclaimer of Warranty.",
        "THERE IS NO WARRANTY FOR THE PROGRAM, TO THE EXTENT PERMITTED BY APPLICABLE LAW.  EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT HOLDERS AND/OR OTHER PARTIES PROVIDE THE PROGRAM \"AS IS\" WITHOUT WARRANTY OF ANY KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE PROGRAM IS WITH YOU.  SHOULD THE PROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF ALL NECESSARY SERVICING, REPAIR OR CORRECTION.",
        "16. Limitation of Liability.",
        "IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MODIFIES AND/OR CONVEYS THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES, INCLUDING ANY GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED TO LOSS OF DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER PROGRAMS), EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH DAMAGES.",
    ]

    private let flow: WelcomeFlow

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Before You Start")
        navigationItem.largeTitleDisplayMode = .always
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = WelcomeFlow.groupedBackground
        let body = UILabel().with {
            $0.text = String(localized: "AI can make mistakes. Check important information before you rely on it.")
            $0.numberOfLines = 0
            $0.adjustsFontForContentSizeCategory = true
            $0.font = .preferredFont(forTextStyle: .body)
            $0.textColor = .label
        }
        let noteAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.preferredFont(forTextStyle: .footnote),
            .foregroundColor: UIColor.secondaryLabel,
            // English in every language, otherwise German line-height sizing truncates the end.
            NSAttributedString.Key(kCTLanguageAttributeName as String): "en",
        ]
        let notes = Self.disclaimer.map { text in
            UILabel().with {
                $0.numberOfLines = 0
                $0.adjustsFontForContentSizeCategory = true
                $0.attributedText = NSAttributedString(string: text, attributes: noteAttrs)
                $0.accessibilityLanguage = "en"
            }
        }
        let stack = UIStackView(arrangedSubviews: [body] + notes).with {
            $0.axis = .vertical
            $0.alignment = .leading
            $0.spacing = 14
            $0.setCustomSpacing(24, after: body)
        }
        installWelcomeScrollPage(body: stack, actionBar: WelcomeActionBar(title: String(localized: "Get Started")) { [weak self] in self?.flow.finish() })
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }
}

final class WelcomeSyncPage: UIViewController {
    private let flow: WelcomeFlow

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    #if DEBUG
        static let fixtureKey = "FLOWDOWN_SYNC_FIXTURE"
    #endif

    static func offersSync(supported: Bool, enabled: Bool, accountStatus: CKAccountStatus?) -> Bool { supported && !enabled && accountStatus == .available }

    /// Not offered when iCloud has not answered after `timeout`: the switch is in Settings too.
    static func isOffered(timeout: Duration = .seconds(2)) async -> Bool {
        let env = ProcessInfo.processInfo.environment
        #if DEBUG
            if let fixture = env[fixtureKey] { return offersSync(supported: true, enabled: SyncSettings.isSyncEnabled, accountStatus: fixture == "available" ? .available : nil) }
        #endif
        guard !SyncSettings.isSyncEnabled, env["XCTestConfigurationFilePath"] == nil else { return false }
        return await answer(within: timeout) {
            let areaEnv = FDConvDataArea.currentEnvironment(syncEnabled: true)
            return areaEnv.ubiquityContainer != nil && areaEnv.ubiquityIdentityToken != nil
        }
    }

    /// What `lookup` says, or no when it takes longer than `timeout`. It blocks its thread and cannot be cancelled,
    /// so it is left behind (a task group would wait for it).
    static func answer(within timeout: Duration, of lookup: @escaping @Sendable () -> Bool) async -> Bool {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        DispatchQueue.global(qos: .userInitiated).async { answer.yield(lookup()) }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            answer.yield(false)
        }
        defer { timer.cancel() }
        return await answers.first { _ in true } ?? false
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = WelcomeFlow.groupedBackground
        let titleLabel = UILabel().with {
            $0.text = String(localized: "iCloud Sync")
            $0.font = WelcomeFlow.titleFont
            $0.textColor = .label
            $0.textAlignment = .center
            $0.adjustsFontSizeToFitWidth = true
            $0.minimumScaleFactor = 0.7
            $0.accessibilityTraits = .header
        }
        let messageLabel = UILabel().with {
            $0.text = String(localized: "Keep your chats in sync across your iPhone, iPad, and Mac.")
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.numberOfLines = 0
        }
        let bar = WelcomeActionBar(
            title: String(localized: "Enable iCloud Sync"), secondaryTitle: String(localized: "Not Now"),
            action: { [weak self] in self?.enableSync() }, secondaryAction: { [weak self] in self?.flow.showCaution() },
        )
        let textStack = UIStackView(arrangedSubviews: [titleLabel, messageLabel]).with {
            $0.axis = .vertical
            $0.spacing = 12
        }
        [textStack, bar].forEach(view.addSubview)
        textStack.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(24)
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide).inset(32)
        }
        bar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    /// Enables iCloud Sync from onboarding, delegating persistence and error rollback strictly to
    /// `DataAreaSwitchCoordinator.shared.setSyncEnabled(true)` without pre-setting `SyncSettings.isSyncEnabled`
    /// (Ato 5807 High 4).
    static func performEnableSync() async {
        _ = try? await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
    }

    private func enableSync() {
        Task { await Self.performEnableSync() }
        flow.showCaution(replacing: self)
    }
}
