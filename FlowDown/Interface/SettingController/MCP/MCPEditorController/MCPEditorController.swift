import Combine
import ConfigurableKit
import Storage
import UIKit

class MCPEditorController: SettingPageController {
    let serverId: ModelContextServer.ID
    var cancellables: Set<AnyCancellable> = []
    let moreActionsBarItem = UIBarButtonItem.duoItem(
        title: String(localized: "More Actions"),
        symbol: "ellipsis",
        priority: .low,
    )
    lazy var menuHost = MenuHost.makeMCPServerHost(
        viewController: self,
        screen: .mcpEditorBar,
        barItemProvider: { [weak self] in self?.moreActionsBarItem },
        onAuthChanged: { [weak self] in self?.refreshUI() },
        onDidDelete: { [weak self] _ in self?.navigationController?.popViewController(animated: true) },
    )

    init(clientId: ModelContextServer.ID) {
        serverId = clientId
        super.init(title: "Edit MCP Server")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItems = makeEditorNavBarItems(
            doneSelector: #selector(checkTapped), actionsItem: moreActionsBarItem,
            menu: deferredMenu { [weak self] in self?.makeMoreActionsMenuElements() ?? [] },
        )
        observePopWhenRemoved(MCPService.shared.servers, contains: { [serverId] in $0.contains { $0.id == serverId } }, storeIn: &cancellables)
        MCPService.shared.authorizationStates.map { [serverId] in $0[serverId] }.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in if let self, isVisible { refreshUI() } }
            .store(in: &cancellables)
        MCPService.shared.secretStateChangedPublisher.ensureMainThread()
            .sink { [weak self] _ in if let self, isVisible { refreshUI() } }
            .store(in: &cancellables)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshUI()
    }

    @objc func checkTapped() {
        navigationController?.popViewController(animated: true)
        MCPService.shared.ensureOrReconnect(serverId)
    }

    @objc func exportTapped() {
        MCPServerMenuExecutor.exportServer(serverID: serverId, from: self, barItem: moreActionsBarItem)
    }

    @objc func deleteTapped() {
        guard let subject = MCPServerMenuExecutor.subject(for: serverId) else { return }
        let plan = MenuPlanner.plan(subject: subject, place: menuHost.place, surface: .barButton, facts: MenuFacts())
        if case let .item(deleteItem) = plan.sections.last?.last {
            menuHost.execute(deleteItem, subject: subject)
        }
    }

    private func editServer(updatesSecrets: Bool = false, _ block: @escaping (inout ModelContextServer) -> Void) {
        MCPService.shared.edit(identifier: serverId, updatesSecrets: updatesSecrets, block: block)
        refreshUI()
    }

    override func setupContentViews() {
        super.setupContentViews()
        guard let server = MCPService.shared.server(with: serverId) else { return }
        if !server.comment.isEmpty {
            addHeader("Comment")
            addRawFooter(server.comment, separator: false)
        }

        addSeparator()
        addToggleRow(
            icon: "power", title: "Enabled",
            description: "Determine if this MCP server is enabled. Tools are only updated when this server is enabled.",
            isOn: MCPService.shared.isEnabled(for: serverId),
        ) { [weak self] value in
            guard let self else { return }
            MCPService.shared.setEnabled(value, for: serverId)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                self?.refreshUI()
            }
        }

        addHeader("Connection")
        addInfoRow(icon: "gear", title: "Connection Type", description: "The transport protocol to use for this client.", value: server.type.rawValue.uppercased(), menu: { [weak self] view in
            [menuAction("Streamable HTTP", icon: "network") {
                self?.editServer { $0.update(\.type, to: .http) }
                view.configure(value: String(localized: "Streamable HTTP"))
            }]
        })
        addInfoRow(icon: "link", title: "Endpoint", description: "The URL endpoint for this MCP server. Most of them requires /mcp/ suffix.", value: server.endpoint.isEmpty ? String(localized: "Not Configured") : server.endpoint, tap: { [weak self] view in
            guard let self else { return }
            view.parentViewController?.presentInputAlert(
                title: "Edit Endpoint", message: "The URL endpoint for this MCP server. Most of them requires /mcp/ suffix.",
                placeholder: "\("https://")", text: server.endpoint.isEmpty ? "https://" : server.endpoint,
            ) { [weak self] output in
                let endpoint = output.trimmingCharacters(in: .whitespacesAndNewlines)
                self?.editServer { $0.update(\.endpoint, to: endpoint) }
                view.configure(value: endpoint.isEmpty ? String(localized: "Not Configured") : endpoint)
            }
        })
        let headerValue: String = if let missing = MCPService.shared.missingSecretMessage(forServer: serverId) {
            missing
        } else {
            server.header.isEmpty ? String(localized: "No Headers") : String(localized: "Configured")
        }
        addInfoRow(icon: "list.bullet", title: "Headers", description: "This value will be added to the request as additional header.", value: headerValue, tap: { [weak self] view in
            guard let self, let client = MCPService.shared.server(with: serverId) else { return }
            (view.parentViewController ?? self).presentJsonMapEditor(title: "Edit Headers", text: client.header) { [weak self] object, wasEdited in
                let json = object.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
                let header = json ?? ""
                // An empty editor may only mean that the headers are not on this device yet. Storing that would delete them
                // everywhere, so it takes somebody who typed and emptied it.
                guard header != client.header || (header.isEmpty && wasEdited) else { return }
                self?.editServer(updatesSecrets: true) { $0.update(\.header, to: header) }
            }
        })

        setupAuthenticationViews(server)
        addIdentifierFooter(image: .modelCloud, tintColor: .separator, identifier: serverId)
    }

    func setupAuthenticationViews(_ server: ModelContextServer) {
        addHeader("Sign-In")
        if MCPOAuthManager.hasManualAuthorization(server) {
            addInfoRow(icon: "key", title: "Sign In", description: "This server uses the Authorization field above. To sign in instead, clear that field.", value: "Authorization")
            return
        }

        let state = MCPService.shared.authorizationState(for: serverId)
        let signedIn = MCPService.shared.oauth.isSignedIn(server)
        let statusText: String = switch state {
        case _ where signedIn: String(localized: "Signed In")
        case .signInRequired: String(localized: "Sign-In Required")
        case .clientIDRequired: String(localized: "Client ID Required")
        case .unsupported: String(localized: "Not Supported")
        case .none, .signedIn: String(localized: "Not Required")
        }
        var statusDescription = String(localized: "When this server asks for authorization, tap Sign In. Your sign-in stays on this device and is never synced or exported.")
        if case let .unsupported(reason) = state { statusDescription = reason }

        let statusView = ConfigurableInfoView().setTapBlock { [weak self] _ in
            guard let self else { return }
            if signedIn { MCPSignInFlow.signOut(serverID: serverId, from: self) { [weak self] in self?.refreshUI() } }
            else { MCPSignInFlow.signIn(serverID: serverId, from: self) { [weak self] in self?.refreshUI() } }
        }
        statusView.configure(icon: UIImage(systemName: signedIn ? "person.crop.circle.badge.checkmark" : "person.badge.key"))
        statusView.configure(title: signedIn ? String(localized: "Sign Out") : String(localized: "Sign In"))
        statusView.configure(description: .init(statusDescription))
        statusView.configure(value: statusText)
        addRow(statusView)
    }

    func refreshUI() {
        stackView.arrangedSubviews.forEach { $0.removeFromSuperview() }
        setupContentViews()
        for case let separator as SeparatorView in stackView.subviews {
            separator.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([separator.heightAnchor.constraint(equalToConstant: 1), separator.widthAnchor.constraint(equalTo: stackView.widthAnchor)])
        }
    }

    func testConfiguration() {
        MCPServerMenuExecutor.verifyConfiguration(serverID: serverId, from: self)
    }

    func makeMoreActionsMenuElements() -> [UIMenuElement] {
        guard let server = MCPService.shared.server(with: serverId),
              let subject = MCPServerMenuExecutor.subject(for: serverId),
              case let .mcpServer(ref) = subject
        else { return [] }

        let renderer = menuHost.makeRenderer(for: subject)
        var primaryActions: [UIMenuElement] = []
        if ref.requiresLogin {
            primaryActions.append(renderer.renderItem(MenuLayout.item(ref.isLoggedIn ? .signOutMCPServer : .signInMCPServer)))
        }
        primaryActions.append(renderer.renderItem(MenuLayout.item(.verifyMCPServerConfig)))
        primaryActions.append(renderer.renderItem(MenuLayout.item(.exportMCPServer)))

        var sections: [UIMenuElement] = [
            inlineMenu(primaryActions),
            inlineMenu([menuAction("Nickname…", subtitle: server.name.isEmpty ? String(localized: "Not Configured") : server.name, icon: "tag") { [weak self] in self?.editNickname() }]),
        ]
        if let advanced = makeAdvancedMenu(for: server) { sections.append(advanced) }

        let plan = MenuPlanner.plan(subject: subject, place: menuHost.place, surface: .barButton, facts: MenuFacts())
        if case let .item(deleteItem) = plan.sections.last?.last {
            sections.append(inlineMenu([renderer.renderItem(deleteItem)]))
        }
        return sections
    }

    func editNickname() {
        guard let server = MCPService.shared.server(with: serverId) else { return }
        presentInputAlert(title: "Edit Nickname", message: "Custom display name for this MCP server.", placeholder: "Nickname (Optional)", text: server.name) { [weak self] output in
            self?.editServer { $0.update(\.name, to: output) }
        }
    }

    private func makeAdvancedMenu(for server: ModelContextServer) -> UIMenu? {
        guard !MCPOAuthManager.hasManualAuthorization(server) else { return nil }
        let manual = MCPService.shared.oauth.manualClient(for: server)
        var children: [UIMenuElement] = [
            menuAction(
                "Client ID…",
                subtitle: manual.map { $0.clientID.count > 24 ? "\($0.clientID.prefix(10))…\($0.clientID.suffix(10))" : $0.clientID } ?? String(localized: "Automatic"),
                icon: "person.text.rectangle",
            ) { [weak self] in
                if let self { MCPSignInFlow.promptClientID(serverID: serverId, from: self, context: .settings) { [weak self] in self?.refreshUI() } }
            },
        ]
        if manual != nil {
            children.append(menuAction("Use Automatic Client ID", icon: "arrow.uturn.backward") { [weak self] in
                guard let self else { return }
                MCPService.shared.setManualClient(serverID: serverId, clientID: "", clientSecret: nil)
                refreshUI()
            })
        }
        return inlineMenu("Advanced", children)
    }
}
