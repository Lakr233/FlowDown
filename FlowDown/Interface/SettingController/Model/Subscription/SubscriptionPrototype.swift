#if DEBUG
    import Combine
    import Storage
    import UIKit

    /// Made-up accounts to look at the pages with. Nothing is kept, sent or signed in to.
    /// - `FLOWDOWN_DEBUG_SUBSCRIPTION`: `none` (default), `signedIn`, `elsewhere` or `expired`, the account at launch.
    /// - `FLOWDOWN_DEBUG_NOTICE`: `limit` or `expired`, the notice at the end of the open conversation.
    @MainActor
    final class SubscriptionPrototype: SubscriptionAccountStore {
        static let shared = SubscriptionPrototype()

        nonisolated static let notice: SubscriptionNotice? = switch ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_NOTICE"] {
        case "limit": .init(provider: .chatGPT, accountID: accountID, reason: .usageLimit)
        case "expired": .init(provider: .chatGPT, accountID: accountID, reason: .signInExpired)
        default: nil
        }

        private nonisolated static let accountID = "prototype.chatgpt"
        private static func sample(_ state: SubscriptionAccountInfo.State) -> SubscriptionAccountInfo {
            let models: [(String, Set<ModelCapabilities>)] = [
                ("GPT-6.2 Sol", [.visual, .tool]), ("GPT-6.1 Sol", [.visual, .tool]),
                ("Sample Model A", [.tool]), ("Sample Model B", [.tool]), ("Sample Model C", [.tool]),
            ]
            return .init(id: accountID, provider: .chatGPT, email: "lin@example.com", state: state, models: models.map { name, capabilities in
                .init(id: "\(accountID)/\(name)", name: name, capabilities: capabilities)
            })
        }

        let accounts: CurrentValueSubject<[SubscriptionAccountInfo], Never>

        private init() {
            let state: SubscriptionAccountInfo.State? = switch ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_SUBSCRIPTION"] {
            case "signedIn": .signedIn
            case "elsewhere": .notSignedInHere
            case "expired": .expired
            default: nil
            }
            accounts = .init(state.map { [Self.sample($0)] } ?? [])
        }

        func signIn(to _: SubscriptionProvider, accountID _: String?, from _: UIViewController) async throws -> SubscriptionSignIn {
            try await Task.sleep(for: .seconds(1.5))
            let isFirst = accounts.value.isEmpty
            if isFirst { accounts.value = [Self.sample(.signedIn)] } else { edit { $0.state = .signedIn } }
            return .init(accountID: Self.accountID, isFirst: isFirst)
        }

        func signOut(accountID _: String) { edit { $0.state = .notSignedInHere } }
        func remove(accountID _: String) { accounts.value = [] }
        func setModel(_ modelID: String, isOn: Bool, accountID _: String) {
            edit { account in account.models.firstIndex { $0.id == modelID }.map { account.models[$0].isOn = isOn } }
        }

        private func edit(_ change: (inout SubscriptionAccountInfo) -> Void) {
            guard var account = accounts.value.first else { return }
            change(&account)
            accounts.value = [account]
        }
    }
#endif
