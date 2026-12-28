import ConfigurableKit
import Storage
import UIKit

extension SettingController {
    class SettingContent: SettingPageController {
        #if targetEnvironment(macCatalyst)
            let closeButton: ImageCircleButton = if #available(macCatalyst 26, *) {
                .init(name: "xmark", distinctStyle: .none, inset: 8)
            } else {
                .init(name: "xmark", distinctStyle: .border, inset: 8)
            }
        #endif

        nonisolated(unsafe) let objects: [ConfigurableObject] = {
            var objects: [ConfigurableObject] = [
                .init(icon: "gear", title: "General", explain: "Change the behavior of the application, adjust text sizes, tuning editor behavior.", ephemeralAnnotation: .page { GeneralController() }),
                .init(icon: "bolt", title: "Inference", explain: "Configure global prompt, adjust parameters when inferencing.", ephemeralAnnotation: .page { InferenceController() }),
                .init(icon: "doc.text.magnifyingglass", title: "Model", explain: "Manage language model providers or download local models.", ephemeralAnnotation: .page { ModelController() }),
                .init(icon: "hammer", title: "Tools", explain: "Choose which tools models can use and manage MCP servers.", ephemeralAnnotation: .page { ToolsController() }),
            ]
            #if !targetEnvironment(macCatalyst)
                objects.append(.init(icon: "puzzlepiece.extension", title: "Extensions", explain: "Set up the FlowDown keyboard and system translation.", ephemeralAnnotation: .page { ExtensionsController() }))
            #endif
            objects += [
                .init(icon: "lock.shield", title: "Data", explain: "Get control of your data, configure cloud sync, or reset the app.", ephemeralAnnotation: .page { DataControlController() }),
                .init(icon: "key", title: "Permission", explain: "Manage permissions for the application. Your privacy is important to us.", ephemeralAnnotation: .page { PermissionController() }),
                .init(icon: "envelope", title: "Support", explain: "Have any questions or just wanna keep in touch? Contact us.", ephemeralAnnotation: .page { SupportController() }),
            ]
            return objects
        }()

        init() { super.init(title: "Settings") }

        override func viewDidLoad() {
            super.viewDidLoad()
            #if targetEnvironment(macCatalyst)
                scrollView.scrollIndicatorInsets = .init(top: 8, left: 0, bottom: 8, right: 0)
                navigationController?.setNavigationBarHidden(true, animated: false)
            #endif
        }

        override func setupContentViews() {
            super.setupContentViews()
            #if targetEnvironment(macCatalyst)
                closeButton.isAccessibilityElement = true
                closeButton.accessibilityLabel = String(localized: "Close")
                closeButton.accessibilityTraits = .button
                if #available(macCatalyst 26, *) {
                    let closeItem = UIBarButtonItem(customView: closeButton)
                    closeItem.title = String(localized: "Close")
                    closeItem.accessibilityLabel = String(localized: "Close")
                    closeItem.keepsOutOfOverflow()
                    navigationItem.rightBarButtonItem = closeItem
                } else {
                    let closeView = UIView()
                    closeView.addSubview(closeButton)
                    closeButton.snp.makeConstraints { make in
                        make.top.right.bottom.equalToSuperview()
                        make.width.height.equalTo(32)
                    }
                    addRow(closeView, separator: false)
                }
                closeButton.actionBlock = { [weak self] in self?.navigationController?.dismiss(animated: true) }
            #else
                // A system item keeps its symbol and title wherever the bar
                // puts it, including a vertical bar on iPhone Duo.
                let closeItem = UIBarButtonItem(
                    systemItem: .close,
                    primaryAction: .init { [weak self] _ in
                        self?.navigationController?.dismiss(animated: true)
                    },
                )
                closeItem.accessibilityLabel = String(localized: "Close")
                closeItem.keepsOutOfOverflow()
                navigationItem.rightBarButtonItem = closeItem
            #endif

            addRow(SettingHeaderView())
            addRows(objects)
            addRow(SettingFooterView().with {
                $0.onShowWelcome = { [weak self] in if let self, presentedViewController == nil { WelcomeFlow.present(from: self) } }
            }, separator: false)
            addRow(UIView(), separator: false)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            #if targetEnvironment(macCatalyst)
                if #available(macCatalyst 26, *) {
                    if let nav = navigationController, nav.isNavigationBarHidden {
                        nav.setNavigationBarHidden(false, animated: animated)
                    }
                } else {
                    navigationController?.setNavigationBarHidden(true, animated: animated)
                }
            #endif
            scrollView.flashScrollIndicators()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            #if targetEnvironment(macCatalyst)
                guard let nav = navigationController, nav.isNavigationBarHidden else { return }
                if #available(macCatalyst 26, *) {
                    nav.setNavigationBarHidden(false, animated: animated)
                } else if nav.viewControllers.count > 1 {
                    nav.setNavigationBarHidden(false, animated: animated)
                }
            #endif
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let entryPage = SettingController.getNextEntryPage() {
                let controllers = entryPage.makeControllers()
                if controllers.count == 1, let first = controllers.first {
                    navigationController?.pushViewController(first, animated: true)
                } else if !controllers.isEmpty {
                    navigationController?.setViewControllers([self] + controllers, animated: true)
                }
            }
            view.window?.firstResponder()?.resignFirstResponder()
        }
    }
}

@MainActor
extension SettingController.EntryPage {
    var controller: UIViewController? { makeControllers().last }

    func makeControllers() -> [UIViewController] {
        switch self {
        case .general:
            return [SettingController.SettingContent.GeneralController()]
        case .inference:
            return [SettingController.SettingContent.InferenceController()]
        case .modelManagement:
            return [SettingController.SettingContent.ModelController()]
        case .addCloudModel:
            WelcomeExperience.discardBlankPendingCloudModel()
            let model = ModelManager.shared.newCloudModel(profile: CloudModel(deviceId: Storage.deviceId))
            WelcomeExperience.setPendingCloudModel(model.id)
            return [
                SettingController.SettingContent.ModelController(),
                CloudModelEditorController(identifier: model.id),
            ]
        case .downloadLocalModel:
            return [
                SettingController.SettingContent.ModelController(),
                HubModelDownloadController(),
            ]
        case .tools:
            return [SettingController.SettingContent.ToolsController()]
        #if !targetEnvironment(macCatalyst)
            case .extensions:
                return [SettingController.SettingContent.ExtensionsController()]
            case .keyboard:
                return [
                    SettingController.SettingContent.ExtensionsController(),
                    SettingController.SettingContent.KeyboardSettingsController(),
                ]
        #endif
        case .dataControl:
            return [SettingController.SettingContent.DataControlController()]
        case .permission:
            return [SettingController.SettingContent.PermissionController()]
        case .support:
            return [SettingController.SettingContent.SupportController()]
        case let .chatTemplateEditor(id):
            return [ChatTemplateEditorController(templateIdentifier: id)]
        }
    }
}

extension SettingController.SettingContent {
    class SettingHeaderView: UIView {
        let iconImageView = UIImageView(image: .avatar).with {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 16
            $0.layer.cornerCurve = .continuous
            $0.layerBorderWidth = 1
            $0.layerBorderColor = .systemGray4.withAlphaComponent(0.5)
            $0.clipsToBounds = true
            $0.snp.makeConstraints { $0.width.height.equalTo(64) }
        }
        let label = UILabel().with {
            $0.text = String(localized: "Settings")
            $0.numberOfLines = 0
            $0.textAlignment = .center
            $0.font = .preferredFont(forTextStyle: .body).bold
            $0.textColor = .label
        }
        let descriptionLabel = UILabel().with {
            $0.text = String(localized: "Change application behavior, manage language model providers, and get control of your data.")
            $0.numberOfLines = 0
            $0.textAlignment = .center
            $0.font = .preferredFont(forTextStyle: .body)
            $0.textColor = .label
        }

        init() {
            super.init(frame: .zero)
            let stack = UIStackView(arrangedSubviews: [iconImageView, label, descriptionLabel]).with {
                $0.axis = .vertical
                $0.alignment = .center
                $0.spacing = 8
                $0.setCustomSpacing(16, after: iconImageView)
            }
            addSubview(stack)
            stack.snp.makeConstraints { $0.edges.equalToSuperview() }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }
    }

    class SettingFooterView: UIView {
        let stackView = UIStackView().with {
            $0.axis = .vertical
            $0.alignment = .center
            $0.spacing = 8
        }
        let versionLabel: UILabel = {
            let base = String(format: String(localized: "Version %@ (%@)"), String(AnchorVersion.version), String(AnchorVersion.build))
            #if DEBUG
                let text = base + " 🐦"
            #else
                let text = base
            #endif
            return SettingFooterView.makeCaption(text, monospaced: false)
        }()
        var onShowWelcome: () -> Void = {}
        let buildTimeLabel = SettingFooterView.makeCaption(BuildInfo.buildTime, monospaced: true)
        let commitLabel = SettingFooterView.makeCaption(BuildInfo.commitID.isEmpty ? "N/A" : String(BuildInfo.commitID), monospaced: true)

        init() {
            super.init(frame: .zero)
            addSubview(stackView)
            [versionLabel, buildTimeLabel, commitLabel].forEach(stackView.addArrangedSubview)
            stackView.snp.makeConstraints { $0.edges.equalToSuperview() }

            versionLabel.isUserInteractionEnabled = true
            versionLabel.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(versionLongPressed(_:))))
            versionLabel.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Show Welcome Screen")) { [weak self] _ in
                    self?.onShowWelcome()
                    return true
                },
            ]
        }

        @objc private func versionLongPressed(_ recognizer: UILongPressGestureRecognizer) {
            if recognizer.state == .began { onShowWelcome() }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }

        private static func makeCaption(_ text: String, monospaced: Bool) -> UILabel {
            UILabel().with {
                $0.text = text
                let font = UIFont.preferredFont(forTextStyle: .caption2)
                $0.font = monospaced ? font.monospaced : font
                $0.textColor = .tertiaryLabel
                $0.textAlignment = .center
                $0.numberOfLines = 1
            }
        }
    }
}
