import Combine
import ConfigurableKit
import UIKit

final class SubscriptionAccountController: SettingPageController {
    private let accountID: SubscriptionAccountInfo.ID
    private var announcesPlan: Bool
    private lazy var menuHost = MenuHost.makeModelHost(viewController: self, screen: .modelEditorBar)
    private var cancellables: Set<AnyCancellable> = []

    init(accountID: SubscriptionAccountInfo.ID, announcesPlan: Bool = false) {
        self.accountID = accountID
        self.announcesPlan = announcesPlan
        super.init(title: "\(SubscriptionAccounts.account(accountID)?.provider.name ?? "")")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard let accounts = SubscriptionAccounts.store?.accounts else { return }
        // A switch the person turns changes nothing else on the page.
        accounts.compactMap { [accountID] in $0.first { $0.id == accountID } }
            .removeDuplicates { $0.state == $1.state && $0.models.map(\.id) == $1.models.map(\.id) }
            .dropFirst().ensureMainThread().sink { [weak self] _ in self?.refreshUI() }.store(in: &cancellables)
        observePopWhenRemoved(accounts, contains: { [accountID] in $0.contains { $0.id == accountID } }, storeIn: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard announcesPlan, let name = SubscriptionAccounts.account(accountID)?.provider.name else { return }
        announcesPlan = false
        presentSettingAlert(
            title: "You're using your \(name) plan",
            message: "Messages you send with these models use your \(name) plan. Manage usage in your \(name) settings.",
            confirmTitle: "Got it",
        )
    }

    override func setupContentViews() {
        super.setupContentViews()
        guard let account = SubscriptionAccounts.account(accountID) else { return }
        let provider = account.provider

        addHeader("Account")
        addTextRow(icon: "person.crop.circle", title: "\(account.email)", description: account.problem.map { "\($0)" } ?? "Using \(provider.name) Plan")
        if account.state != .signedIn {
            addActionRow(icon: "person.badge.key", title: "Sign In on This Device", description: "Your sign-in isn't synced. Sign in once on each device.") { controller in
                Task { await SubscriptionAccounts.signIn(to: provider, accountID: account.id, from: controller) }
            }
        }
        addActionRow(icon: "chart.bar", title: "Manage Usage", description: "View your usage or adjust FlowDown's limit in \(provider.name) settings.") { controller in
            SubscriptionAccounts.manageUsage(of: provider, from: controller)
        }

        addHeader("Models")
        for model in account.models {
            addRow(ConfigurableToggleActionView().with {
                $0.configure(icon: .modelCloud)
                $0.configure(title: "\(model.name)")
                $0.configure(description: "\(model.capabilitiesText)")
                $0.boolValue = model.isOn
                $0.actionBlock = { SubscriptionAccounts.store?.setModel(model.id, isOn: $0, accountID: account.id) }
            })
        }
        addFooter("Models you turn off don't appear in the model menu. The model list comes from \(provider.name) and updates automatically.")

        addHeader("Sign-In")
        if account.state == .signedIn {
            addActionRow(icon: "rectangle.portrait.and.arrow.right", title: "Sign Out", description: "Sign out on this device. The account and its models are kept.") { controller in
                controller.presentSettingAlert(
                    title: "Sign Out?", message: "You'll need to sign in again to use these models on this device.",
                    confirmTitle: "Sign Out", cancelTitle: "Cancel",
                    onConfirm: { SubscriptionAccounts.store?.signOut(accountID: account.id) },
                )
            }
        }
        addActionRow(icon: "trash", title: "Remove Account", description: "Remove this account and its models. Your conversations are kept.", destructive: true) { [weak self] _ in
            self?.menuHost.execute(MenuLayout.item(.removeSubscriptionAccount), subject: account.menuSubject)
        }
    }
}
