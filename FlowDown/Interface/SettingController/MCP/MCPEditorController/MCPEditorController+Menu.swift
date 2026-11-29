//
//  MCPEditorController+Menu.swift
//  FlowDown
//

import AlertController
import Storage
import UIKit

extension MCPEditorController {
    /// Built each time it opens, so the subtitles show the current nickname
    /// and Client ID.
    func buildMoreActionsMenu() -> UIMenu {
        let deferred = UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.makeMoreActionsMenuElements() ?? [])
        }
        return UIMenu(children: [deferred])
    }

    func makeMoreActionsMenuElements() -> [UIMenuElement] {
        guard let server = MCPService.shared.server(with: serverId) else { return [] }

        let verifyAction = UIAction(
            title: String(localized: "Verify Configuration"),
            image: UIImage(systemName: "testtube.2"),
        ) { [weak self] _ in
            self?.testConfiguration()
        }
        let exportAction = UIAction(
            title: String(localized: "Export Server"),
            image: UIImage(systemName: "square.and.arrow.up"),
        ) { [weak self] _ in
            self?.exportTapped()
        }
        let nicknameAction = UIAction(
            title: String(localized: "Nickname…"),
            subtitle: server.name.isEmpty ? String(localized: "Not Configured") : server.name,
            image: UIImage(systemName: "tag"),
        ) { [weak self] _ in
            self?.editNickname()
        }
        let deleteAction = UIAction(
            title: String(localized: "Delete Server"),
            image: UIImage(systemName: "trash"),
            attributes: [.destructive],
        ) { [weak self] _ in
            self?.deleteTapped()
        }

        var sections: [UIMenuElement] = [
            UIMenu(title: "", options: [.displayInline], children: [verifyAction, exportAction]),
            UIMenu(title: "", options: [.displayInline], children: [nicknameAction]),
        ]
        if let advanced = makeAdvancedMenu(for: server) {
            sections.append(advanced)
        }
        sections.append(UIMenu(title: "", options: [.displayInline], children: [deleteAction]))
        return sections
    }

    func editNickname() {
        guard let server = MCPService.shared.server(with: serverId) else { return }
        let input = AlertInputViewController(
            title: "Edit Nickname",
            message: "Custom display name for this MCP server.",
            placeholder: "Nickname (Optional)",
            text: server.name,
        ) { [weak self] output in
            guard let self else { return }
            MCPService.shared.edit(identifier: serverId) {
                $0.update(\.name, to: output)
            }
            refreshUI()
        }
        present(input, animated: true)
    }

    /// Sign-in lives on this device only, like the Sign-In rows: these read
    /// the Keychain, never the synced server record. A server that uses its
    /// own Authorization header has no Client ID to set.
    private func makeAdvancedMenu(for server: ModelContextServer) -> UIMenu? {
        guard !MCPOAuthManager.hasManualAuthorization(server) else { return nil }
        let manualClient = MCPService.shared.oauth.manualClient(for: server)

        var children: [UIMenuElement] = [
            UIAction(
                title: String(localized: "Client ID…"),
                subtitle: manualClient.map { Self.shortened($0.clientID) } ?? String(localized: "Automatic"),
                image: UIImage(systemName: "person.text.rectangle"),
            ) { [weak self] _ in
                guard let self else { return }
                MCPSignInFlow.promptClientID(serverID: serverId, from: self, context: .settings) { [weak self] in
                    self?.refreshUI()
                }
            },
        ]
        if manualClient != nil {
            children.append(UIAction(
                title: String(localized: "Use Automatic Client ID"),
                image: UIImage(systemName: "arrow.uturn.backward"),
            ) { [weak self] _ in
                guard let self else { return }
                MCPService.shared.setManualClient(serverID: serverId, clientID: "", clientSecret: nil)
                refreshUI()
            })
        }
        return UIMenu(
            title: String(localized: "Advanced"),
            options: .displayInline,
            children: children,
        )
    }

    /// Client IDs can be long opaque strings; the menu shows both ends.
    private static func shortened(_ clientID: String) -> String {
        guard clientID.count > 24 else { return clientID }
        return "\(clientID.prefix(10))…\(clientID.suffix(10))"
    }
}
