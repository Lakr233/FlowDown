import ColorfulX
import SnapKit
import SwifterSwift
import UIKit

final class WelcomePageViewController: UIViewController {
    private static let features: [(String, String.LocalizationValue, String.LocalizationValue)] = [
        ("lock.shield.fill", "Privacy First", "No data collection. Your chats and keys stay on your device."),
        ("icloud.fill", "iCloud Sync", "Seamlessly sync conversations across iPhone, iPad, and Mac (requires iOS 17+)."),
        ("cpu.fill", "Local Intelligence", "Run private, offline MLX models directly on Apple Silicon."),
        ("network", "Universal Cloud", "Connect to any OpenAI-compatible API or custom endpoint."),
        ("sparkles", "Apple Intelligence", "Native support for Apple's foundation models and ecosystem."),
        ("eye.fill", "Visual Understanding", "Analyze images, screenshots, and diagrams with OCR support."),
        ("waveform", "Audio Processing", "Transcribe voice notes and process audio attachments."),
        ("paperclip", "Smart Attachments", "Summarize PDFs and text files locally before sending."),
        ("calendar", "Calendar Tools", "Plan schedules and manage events directly within the chat."),
        ("server.rack", "MCP Integration", "Expand capabilities with Model Context Protocol servers."),
        ("arrow.triangle.branch", "Apple Shortcuts", "Automate workflows and Siri intents deeply integrated with OS."),
        ("brain.head.profile", "Reasoning Mode", "Control chain-of-thought budgets for complex problem solving."),
        ("doc.on.doc.fill", "Chat Templates", "Create and reuse custom personas and system prompts."),
        ("chevron.left.forwardslash.chevron.right", "Open Source", "Transparent architecture. Verify the code, trust the process."),
    ]

    private let onNext: () -> Void
    private var featureViews: [UIView] = []
    private var hasAppeared = false

    init(onNext: @escaping () -> Void) {
        self.onNext = onNext
        super.init(nibName: nil, bundle: nil)
        isModalInPresentation = true
        preferredContentSize = WelcomeFlow.preferredSize
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.tintColor = .accent

        let gradient = AnimatedMulticolorGradientView().with {
            $0.setColors([.accent, .accent, .clear, .clear, .clear, .clear, .clear, .clear], animated: false)
            $0.renderScale = 0.1
            $0.noise = 0
            $0.speed /= 2
            $0.frameLimit = 30
            $0.alpha = 0.1
        }
        view.addSubview(gradient)
        gradient.snp.makeConstraints { $0.edges.equalToSuperview() }

        let stack = UIStackView().with {
            $0.axis = .vertical
            $0.spacing = 18
            $0.distribution = .fillProportionally
        }
        populate(stack)
        installWelcomeScrollPage(
            body: stack,
            actionBar: WelcomeActionBar(title: String(localized: "Next")) { [weak self] in self?.onNext() },
            insets: UIEdgeInsets(top: 28, left: 24, bottom: 28, right: 24),
            useSafeAreaOnIOS: true,
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated && hasAppeared)
        hasAppeared = true
        navigationController?.view.tintColor = .accent
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !UIAccessibility.isReduceMotionEnabled else {
            featureViews.forEach { $0.alpha = 1 }
            return
        }
        for (idx, row) in featureViews.enumerated() {
            UIView.animate(withDuration: 0.5, delay: 0.1 * Double(idx), usingSpringWithDamping: 0.9, initialSpringVelocity: 0.4, options: [.curveEaseInOut]) {
                row.alpha = 1
            }
        }
    }

    private func populate(_ stack: UIStackView) {
        let iconContainer = UIView()
        let iconView = UIImageView(image: .avatar).with {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 14
            $0.layer.cornerCurve = .continuous
            $0.addShadow(ofColor: .black, radius: 4, offset: .zero, opacity: 0.1)
            $0.clipsToBounds = true
        }
        iconContainer.addSubview(iconView)
        iconView.snp.makeConstraints { make in
            make.width.height.equalTo(64)
            make.center.height.equalToSuperview()
        }

        let displayName = BrandingLabel.brandingName
        let title = String(localized: "Welcome to\n\(displayName)")
        let titleText = NSMutableAttributedString(string: title, attributes: [.font: WelcomeFlow.titleFont, .foregroundColor: UIColor.label])
        if !displayName.isEmpty, let range = title.range(of: displayName, options: .backwards) {
            titleText.addAttribute(.foregroundColor, value: UIColor.accent, range: NSRange(range, in: title))
        }
        let titleLabel = UILabel().with {
            $0.numberOfLines = 0
            $0.attributedText = titleText
        }
        let subtitleLabel = UILabel().with {
            $0.text = String(localized: "Your privacy-first AI workspace. Blend local intelligence with powerful cloud models in one seamless experience.")
            $0.font = .preferredFont(forTextStyle: .body)
            $0.textColor = .secondaryLabel
            $0.numberOfLines = 0
        }
        let separator = UIView().with { $0.backgroundColor = .separator }
        separator.snp.makeConstraints { $0.height.equalTo(0.75) }
        [iconContainer, titleLabel, subtitleLabel, separator].forEach(stack.addArrangedSubview)

        for (index, (symbol, title, detail)) in Self.features.enumerated() {
            let icon = UIImageView(image: UIImage(systemName: symbol)?.applyingSymbolConfiguration(.init(pointSize: 16, weight: .medium))).with {
                $0.contentMode = .scaleAspectFit
                $0.tintColor = .accent
            }
            icon.snp.makeConstraints { $0.width.height.equalTo(28) }
            let rowTitle = UILabel().with {
                $0.text = String(localized: title)
                $0.font = .preferredFont(forTextStyle: .subheadline).bold
                $0.textColor = .label
            }
            let rowDetail = UILabel().with {
                $0.text = String(localized: detail)
                $0.font = .preferredFont(forTextStyle: .footnote)
                $0.textColor = .secondaryLabel
                $0.numberOfLines = 0
            }
            let textStack = UIStackView(arrangedSubviews: [rowTitle, rowDetail]).with {
                $0.axis = .vertical
                $0.spacing = 2
                $0.alignment = .leading
            }
            let row = UIStackView(arrangedSubviews: [icon, textStack]).with {
                $0.spacing = 14
                $0.alignment = .center
                $0.alpha = 0
                $0.accessibilityElements = [rowTitle, rowDetail]
            }
            featureViews.append(row)
            stack.addArrangedSubview(row)
            if index != Self.features.indices.last { stack.setCustomSpacing(10, after: row) }
        }
        let spacer = UIView()
        spacer.snp.makeConstraints { $0.height.greaterThanOrEqualTo(12) }
        stack.addArrangedSubview(spacer)
    }
}
