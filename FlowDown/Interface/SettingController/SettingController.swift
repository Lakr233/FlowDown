import AlertController
import UIKit

#if targetEnvironment(macCatalyst)
    class SettingController: AlertBaseController {
        override open var keyCommands: [UIKeyCommand]? {
            [UIKeyCommand(title: NSLocalizedString("Back", comment: ""), action: #selector(escapePressed), input: "\u{1b}", modifierFlags: [], propertyList: nil)]
        }

        var content: NavigationController!

        override convenience init() {
            let nav = NavigationController()
            self.init(rootViewController: nav, preferredWidth: Self.preferredSize.width, preferredHeight: Self.preferredSize.height)
            content = nav
            shouldDismissWhenTappedAround = false
            shouldDismissWhenEscapeKeyPressed = true
        }

        override func contentViewDidLoad() {
            super.contentViewDidLoad()
            contentView.backgroundColor = .background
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
        init() {
            super.init(rootViewController: SettingContent())
            navigationBar.prefersLargeTitles = false
            modalPresentationStyle = .formSheet
            modalTransitionStyle = .coverVertical
            view.backgroundColor = .background
            super.preferredContentSize = Self.preferredSize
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

    enum EntryPage {
        case chatTemplateEditor(templateIdentifier: ChatTemplate.ID)
        case modelManagement
        case tools
        case dataControl
    }

    private static var nextEntryPage: EntryPage?
    static func setNextEntryPage(_ page: EntryPage) { nextEntryPage = page }
    static func getNextEntryPage() -> EntryPage? {
        defer { nextEntryPage = nil }
        return nextEntryPage
    }
}
