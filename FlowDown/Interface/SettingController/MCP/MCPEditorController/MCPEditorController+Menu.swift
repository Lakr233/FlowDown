//
//  MCPEditorController+Menu.swift
//  FlowDown
//

import Storage
import UIKit

extension MCPEditorController {
    /// The menu has nothing to offer while the server uses its own
    /// Authorization header, so the button leaves the bar then.
    func updateNavigationItems() {
        var items = [doneBarItem]
        if let server = MCPService.shared.server(with: serverId),
           !MCPOAuthManager.hasManualAuthorization(server)
        {
            items.append(moreActionsBarItem)
        }
        if navigationItem.rightBarButtonItems != items {
            navigationItem.rightBarButtonItems = items
        }
    }

    func buildMoreActionsMenu() -> UIMenu {
        let deferred = UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.makeMoreActionsMenuElements() ?? [])
        }
        return UIMenu(children: [deferred])
    }

    /// Sign-in lives on this device only, like the Sign-In rows: these read
    /// the Keychain, never the synced server record.
    func makeMoreActionsMenuElements() -> [UIMenuElement] {
        guard let server = MCPService.shared.server(with: serverId),
              !MCPOAuthManager.hasManualAuthorization(server)
        else { return [] }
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
        return [
            UIMenu(
                title: String(localized: "Advanced"),
                options: .displayInline,
                children: children,
            ),
        ]
    }

    /// Client IDs can be long opaque strings; the menu shows both ends.
    private static func shortened(_ clientID: String) -> String {
        guard clientID.count > 24 else { return clientID }
        return "\(clientID.prefix(10))…\(clientID.suffix(10))"
    }
}
