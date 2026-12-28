import AlertController
import Storage
import UIKit

#if targetEnvironment(macCatalyst)
    class SettingController: AlertBaseController {
        override open var keyCommands: [UIKeyCommand]? {
            [UIKeyCommand(title: NSLocalizedString("Back", comment: ""), action: #selector(escapePressed), input: "\u{1b}", modifierFlags: [], propertyList: nil)]
        }

        var content: NavigationController!

        override convenience init() {
            self.init(entryPage: nil)
        }

        convenience init(entryPage: EntryPage?) {
            let nav = NavigationController()
            self.init(rootViewController: nav, preferredWidth: Self.preferredSize.width, preferredHeight: Self.preferredSize.height)
            content = nav
            shouldDismissWhenTappedAround = false
            shouldDismissWhenEscapeKeyPressed = true
            if let entryPage {
                navigate(to: entryPage, animated: false)
            }
        }

        override func contentViewDidLoad() {
            super.contentViewDidLoad()
            contentView.backgroundColor = .background
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if isBeingDismissed || presentingViewController == nil {
                WelcomeExperience.discardBlankPendingCloudModel()
            }
        }

        @objc override func escapePressed() {
            guard presentedViewController == nil else { return }
            if let editor = content.topViewController as? ChatTemplateEditorController, editor.hasUnsavedChanges {
                editor.confirmDiscardingChanges { [weak self] in self?.content.popViewController(animated: true) }
                return
            }
            if content.viewControllers.count > 1 { content.popViewController(animated: true) } else { dismiss(animated: true) }
        }

        class NavigationController: UINavigationController {
            let content = SettingContent()

            init() {
                super.init(rootViewController: content)
                navigationBar.prefersLargeTitles = false
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) { fatalError() }

            override func viewDidLoad() {
                super.viewDidLoad()
                view.alpha = 0
            }

            override func viewWillAppear(_ animated: Bool) {
                super.viewWillAppear(animated)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    UIView.animate(withDuration: 0.25) { self.view.alpha = 1 }
                }
            }
        }
    }
#else
    class SettingController: UINavigationController {
        init(entryPage: EntryPage? = nil) {
            super.init(rootViewController: SettingContent())
            navigationBar.prefersLargeTitles = false
            modalPresentationStyle = .formSheet
            modalTransitionStyle = .coverVertical
            view.backgroundColor = .background
            super.preferredContentSize = Self.preferredSize
            if let entryPage {
                navigate(to: entryPage, animated: false)
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if isBeingDismissed || presentingViewController == nil {
                WelcomeExperience.discardBlankPendingCloudModel()
            }
        }

        /// Pins the modal size once on the outer Settings container so child pages stay at `.zero`
        /// and pushing pages with stacked search bars (Model, Logs) never resizes the sheet.
        override var preferredContentSize: CGSize {
            get { Self.preferredSize }
            set { _ = newValue }
        }

        override func preferredContentSizeDidChange(forChildContentContainer _: any UIContentContainer) {}

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }
    }
#endif

extension SettingController {
    static let preferredSize = CGSize(width: 600, height: 600)

    enum EntryPage: Equatable {
        case general
        case inference
        case modelManagement
        case addCloudModel
        case downloadLocalModel
        case tools
        #if !targetEnvironment(macCatalyst)
            case extensions
            case keyboard
        #endif
        case dataControl
        case permission
        case support
        case chatTemplateEditor(templateIdentifier: ChatTemplate.ID)
    }

    private static var nextEntryPage: EntryPage?
    static func setNextEntryPage(_ page: EntryPage) { nextEntryPage = page }
    static func getNextEntryPage() -> EntryPage? {
        defer { nextEntryPage = nil }
        return nextEntryPage
    }

    var settingsNavigationController: UINavigationController {
        #if targetEnvironment(macCatalyst)
            content
        #else
            self
        #endif
    }

    var rootSettingContent: SettingContent {
        if let existing = settingsNavigationController.viewControllers.first as? SettingContent {
            return existing
        }
        return SettingContent()
    }

    /// Navigates the Settings stack to `entryPage` (or root when `nil`), reusing existing controllers
    /// when possible and maintaining natural back navigation all the way to Settings home.
    func navigate(to entryPage: EntryPage?, animated: Bool) {
        let nav = settingsNavigationController
        let root = rootSettingContent
        let shouldAnimate = animated
            && nav.viewIfLoaded?.window?.windowScene != nil
            && !isBeingPresented
            && !nav.isBeingPresented

        _ = SettingController.getNextEntryPage()

        guard let entryPage else {
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count > 1 {
                nav.setViewControllers([root], animated: shouldAnimate)
            }
            return
        }

        switch entryPage {
        case .general:
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.GeneralController {
                return
            }
        case .inference:
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.InferenceController {
                return
            }
        case .modelManagement:
            WelcomeExperience.discardBlankPendingCloudModel()
            if let existingModel = nav.viewControllers.dropFirst().first as? SettingContent.ModelController {
                if nav.topViewController === existingModel { return }
                nav.popToViewController(existingModel, animated: shouldAnimate)
                return
            }
        case .addCloudModel:
            if let pendingID = WelcomeExperience.pendingCloudModel(),
               let editor = nav.topViewController as? CloudModelEditorController,
               editor.identifier == pendingID,
               let model = ModelManager.shared.cloudModel(identifier: pendingID),
               WelcomeExperience.isBlank(model),
               nav.viewControllers.count >= 2,
               nav.viewControllers[nav.viewControllers.count - 2] is SettingContent.ModelController
            {
                return
            }
            let modelController = (nav.viewControllers.dropFirst().first as? SettingContent.ModelController)
                ?? SettingContent.ModelController()
            WelcomeExperience.discardBlankPendingCloudModel()
            let model = ModelManager.shared.newCloudModel(profile: CloudModel(deviceId: Storage.deviceId))
            WelcomeExperience.setPendingCloudModel(model.id)
            let editor = CloudModelEditorController(identifier: model.id)
            ensureNavigationBarVisible(in: nav, animated: shouldAnimate)
            nav.setViewControllers([root, modelController, editor], animated: shouldAnimate)
            return
        case .downloadLocalModel:
            if nav.topViewController is HubModelDownloadController,
               nav.viewControllers.count >= 2,
               nav.viewControllers[nav.viewControllers.count - 2] is SettingContent.ModelController
            {
                return
            }
            WelcomeExperience.discardBlankPendingCloudModel()
            let modelController = (nav.viewControllers.dropFirst().first as? SettingContent.ModelController)
                ?? SettingContent.ModelController()
            let downloader = HubModelDownloadController()
            ensureNavigationBarVisible(in: nav, animated: shouldAnimate)
            nav.setViewControllers([root, modelController, downloader], animated: shouldAnimate)
            return
        case .tools:
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.ToolsController {
                return
            }
        #if !targetEnvironment(macCatalyst)
            case .extensions:
                WelcomeExperience.discardBlankPendingCloudModel()
                if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.ExtensionsController {
                    return
                }
            case .keyboard:
                WelcomeExperience.discardBlankPendingCloudModel()
                if nav.viewControllers.count == 3,
                   nav.viewControllers[1] is SettingContent.ExtensionsController,
                   nav.viewControllers[2] is SettingContent.KeyboardSettingsController
                {
                    return
                }
        #endif
        case .dataControl:
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.DataControlController {
                return
            }
        case .permission:
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.PermissionController {
                return
            }
        case .support:
            WelcomeExperience.discardBlankPendingCloudModel()
            if nav.viewControllers.count == 2, nav.viewControllers[1] is SettingContent.SupportController {
                return
            }
        case let .chatTemplateEditor(templateIdentifier):
            WelcomeExperience.discardBlankPendingCloudModel()
            if let existing = nav.topViewController as? ChatTemplateEditorController,
               existing.templateIdentifier == templateIdentifier
            {
                return
            }
        }

        let controllers = entryPage.makeControllers()
        ensureNavigationBarVisible(in: nav, animated: shouldAnimate)
        nav.setViewControllers([root] + controllers, animated: shouldAnimate)
    }

    private func ensureNavigationBarVisible(in nav: UINavigationController, animated: Bool) {
        if nav.isNavigationBarHidden {
            nav.setNavigationBarHidden(false, animated: animated)
        }
    }
}

extension FlowDownURLAction.SettingsRoute {
    var entryPage: SettingController.EntryPage? {
        switch self {
        case .root: nil
        case .general: .general
        case .inference: .inference
        case .models: .modelManagement
        case .addCloudModel: .addCloudModel
        case .downloadLocalModel: .downloadLocalModel
        case .tools: .tools
        #if targetEnvironment(macCatalyst)
            // The Mac has neither page, so these links open Settings itself.
            case .extensions, .keyboard: nil
        #else
            case .extensions: .extensions
            case .keyboard: .keyboard
        #endif
        case .dataControl: .dataControl
        case .permission: .permission
        case .support: .support
        }
    }
}
