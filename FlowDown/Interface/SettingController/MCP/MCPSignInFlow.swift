import Storage
import UIKit

@MainActor
enum MCPSignInFlow {
    enum ClientIDPromptContext { case signIn, settings }

    static func signIn(serverID: ModelContextServer.ID, from controller: UIViewController, completion: (@MainActor () -> Void)? = nil) {
        if MCPService.shared.authorizationState(for: serverID) == .clientIDRequired,
           let server = MCPService.shared.server(with: serverID),
           MCPService.shared.oauth.manualClient(for: server) == nil
        {
            promptClientID(serverID: serverID, from: controller) { signIn(serverID: serverID, from: controller, completion: completion) }
            return
        }
        Task { @MainActor in
            defer { completion?() }
            do {
                try await MCPService.shared.signIn(serverID: serverID)
                Indicator.present(title: "Signed In", referencingView: controller.view)
            } catch MCPOAuthError.cancelled {
                return
            } catch MCPOAuthError.clientIDRequired {
                promptClientID(serverID: serverID, from: controller) { signIn(serverID: serverID, from: controller, completion: completion) }
            } catch {
                controller.presentSettingAlert(title: "Sign-In Failed", message: "\(error.localizedDescription)", allowSimpleDispose: true)
            }
        }
    }

    static func signOut(serverID: ModelContextServer.ID, from controller: UIViewController, completion: (@MainActor () -> Void)? = nil) {
        controller.presentSettingAlert(
            title: "Sign Out?", message: "You'll need to sign in again to use this server on this device.",
            confirmTitle: "Sign Out", cancelTitle: "Cancel",
            onConfirm: {
                await MCPService.shared.signOut(serverID: serverID)
                completion?()
            },
        )
    }

    static func promptClientID(
        serverID: ModelContextServer.ID, from controller: UIViewController,
        context: ClientIDPromptContext = .signIn, then: (@MainActor () -> Void)? = nil,
    ) {
        guard let server = MCPService.shared.server(with: serverID) else { return }
        let existing = MCPService.shared.oauth.manualClient(for: server)
        let message: String.LocalizationValue = switch context {
        case .signIn:
            "Enter the Client ID you got when registering FlowDown with this server. Use flowdown://mcp-oauth/callback as the redirect URI."
        case .settings:
            "Only needed if this server can't set up sign-in for FlowDown on its own. When you register FlowDown with the server, use flowdown://mcp-oauth/callback as the redirect URI."
        }
        controller.presentInputAlert(title: "Client ID", message: message, placeholder: "Client ID", text: existing?.clientID ?? "") { clientID in
            let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clientID.isEmpty else {
                MCPService.shared.setManualClient(serverID: serverID, clientID: "", clientSecret: nil)
                return
            }
            // Wait for the first prompt to finish dismissing before presenting the second.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                controller.presentInputAlert(
                    title: "Client Secret", message: "Optional. Leave empty if the server didn't give you one.",
                    placeholder: "Client Secret (Optional)", text: "",
                ) { secret in
                    MCPService.shared.setManualClient(serverID: serverID, clientID: clientID, clientSecret: secret)
                    then?()
                }
            }
        }
    }
}
