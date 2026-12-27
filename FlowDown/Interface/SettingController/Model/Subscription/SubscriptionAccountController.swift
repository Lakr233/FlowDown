import Combine
import ConfigurableKit
import UIKit

final class SubscriptionAccountController: SettingPageController {
    private let accountID: SubscriptionAccountInfo.ID
    private var announcesPlan: Bool
    /// Why there are no models to show.
    private var listFailure: String?
    private lazy var menuHost = MenuHost.makeModelHost(viewController: self, screen: .modelEditorBar)
    private var cancellables: Set<AnyCancellable> = []

    init(accountID: SubscriptionAccountInfo.ID, announcesPlan: Bool = false) {
        self.accountID = accountID
        self.announcesPlan = announcesPlan
        super.init(title: "\(SubscriptionAccountSource.shared.account(accountID)?.provider.title ?? "")")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        let accounts = SubscriptionAccountSource.shared.accounts
        // A switch the person turns changes nothing else on the page.
        accounts.map { [accountID] in $0.first { $0.id == accountID }?.withAllModelsOn }
            .removeDuplicates().dropFirst().ensureMainThread()
            .sink { [weak self] in if $0 != nil { self?.refreshUI() } }.store(in: &cancellables)
        observePopWhenRemoved(accounts, contains: { [accountID] in $0.contains { $0.id == accountID } }, storeIn: &cancellables)
        if SubscriptionAccountSource.shared.account(accountID)?.provider.usesOnDemandCatalog != true {
            Task { [weak self, accountID] in
                do { try await SubscriptionAccountSource.shared.refreshModels(of: accountID) } catch {
                    guard let self, SubscriptionAccountSource.shared.account(accountID)?.models.isEmpty == true else { return }
                    listFailure = error.localizedDescription
                    refreshUI()
                }
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard announcesPlan, let provider = SubscriptionAccountSource.shared.account(accountID)?.provider else { return }
        announcesPlan = false
        SubscriptionAccountSource.announcePlan(of: provider, on: self)
    }

    override func setupContentViews() {
        super.setupContentViews()
        guard let account = SubscriptionAccountSource.shared.account(accountID) else { return }
        let provider = account.provider

        addHeader("Account")
        let statusDescription = account.problem ?? account.accountStatusText
        addTextRow(icon: "person.crop.circle", title: "\(account.identityLabel.nilIfEmpty ?? provider.title)", description: "\(statusDescription)")
        if account.state != .signedIn {
            if provider.isTokenSignIn {
                addActionRow(icon: "person.badge.key", title: "Enter Token on This Device", description: "Your authorization token isn't synced. Enter it once on each device.") { controller in
                    Task { await SubscriptionAccountSource.shared.updateToken(for: account, from: controller) }
                }
            } else {
                addActionRow(icon: "person.badge.key", title: "Sign In on This Device", description: "Your sign-in isn't synced. Sign in once on each device.") { controller in
                    Task { await SubscriptionAccountSource.shared.signIn(to: provider, accountID: account.id, from: controller) }
                }
            }
        }
        addActionRow(icon: "chart.bar", title: "Manage Usage", description: provider.page.manageUsageDescription) { controller in
            SubscriptionAccountSource.manageUsage(of: account, from: controller)
        }

        addHeader("Models")
        if provider.usesOnDemandCatalog {
            let enabledModels = account.models.filter(\.isOn)
            for model in enabledModels {
                addRow(ConfigurableToggleActionView().with {
                    $0.configure(icon: .modelCloud)
                    $0.configure(title: "\(model.name)")
                    $0.configure(description: "\(model.capabilitiesText)")
                    $0.switchView.accessibilityLabel = model.name
                    $0.boolValue = model.isOn
                    $0.actionBlock = { SubscriptionAccountSource.shared.setModel(model.id, isOn: $0, accountID: account.id) }
                })
            }
            if account.state == .signedIn {
                if enabledModels.isEmpty {
                    addFooter("No models enabled yet. Tap Choose Models below to select models.")
                }
                let browseDescription: String.LocalizationValue = provider == .openRouter
                    ? "Browse and enable models from OpenRouter."
                    : "Browse and enable models from \(provider.title)."
                addActionRow(icon: "checklist", title: "Choose Models", description: browseDescription) { controller in
                    controller.navigationController?.pushViewController(SubscriptionModelPickerController(accountID: account.id), animated: true)
                }
            }
        } else {
            for model in account.models {
                addRow(ConfigurableToggleActionView().with {
                    $0.configure(icon: .modelCloud)
                    $0.configure(title: "\(model.name)")
                    $0.configure(description: "\(model.capabilitiesText)")
                    $0.switchView.accessibilityLabel = model.name
                    $0.boolValue = model.isOn
                    $0.actionBlock = { SubscriptionAccountSource.shared.setModel(model.id, isOn: $0, accountID: account.id) }
                })
            }
            if account.models.isEmpty, let listFailure { addRawFooter(listFailure, separator: false) }
        }
        addFooter(provider.page.modelsFooter)

        addHeader("Sign-In")
        if account.state == .signedIn {
            addActionRow(icon: "rectangle.portrait.and.arrow.right", title: "Sign Out", description: provider.page.signOutRowDescription) { controller in
                controller.presentSettingAlert(
                    title: "Sign Out?", message: provider.page.signOutConfirmMessage,
                    confirmTitle: "Sign Out", cancelTitle: "Cancel",
                    onConfirm: { SubscriptionAccountSource.shared.signOut(account, from: controller) },
                )
            }
        }
        addActionRow(icon: "trash", title: "Remove Account", description: "Remove this account and its models. Your conversations are kept.", destructive: true) { [weak self] _ in
            self?.menuHost.execute(MenuLayout.item(.removeSubscriptionAccount), subject: account.menuSubject)
        }
    }
}

private extension SubscriptionAccountInfo {
    var withAllModelsOn: Self {
        var copy = self
        for index in copy.models.indices { copy.models[index].isOn = true }
        return copy
    }
}
