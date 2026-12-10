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
            self.init(rootViewController: nav, preferredWidth: 600, preferredHeight: 600)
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
    class SettingController: FadeBarNavigationController {
        init() {
            super.init(rootViewController: SettingContent())
            navigationBar.prefersLargeTitles = false
            modalPresentationStyle = .formSheet
            modalTransitionStyle = .coverVertical
            view.backgroundColor = .background
        }

        // Pin preferred size so pages with a stacked search bar (Model, Logs) don't resize the form sheet.
        override var preferredContentSize: CGSize {
            get { CGSize(width: 550, height: 550) }
            set { _ = newValue }
        }

        // Keep horizontal bars across the whole stack on iPhone Duo's outer display (iOS 27.1+, Swift 6.4.2).
        #if compiler(>=6.4.2)
            @available(iOS 27.1, *)
            override var preferredVerticalBarBehavior: UIVerticalBarBehavior { .disabled }
            @available(iOS 27.1, *)
            override var childForPreferredVerticalBarBehavior: UIViewController? { nil }
        #endif

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }
    }
#endif

extension SettingController {
    enum EntryPage {
        case chatTemplateEditor(templateIdentifier: ChatTemplate.ID)
        case modelManagement
        case tools
    }

    private static var nextEntryPage: EntryPage?
    static func setNextEntryPage(_ page: EntryPage) { nextEntryPage = page }
    static func getNextEntryPage() -> EntryPage? {
        defer { nextEntryPage = nil }
        return nextEntryPage
    }
}
