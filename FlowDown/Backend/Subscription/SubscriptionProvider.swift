import Foundation

/// A subscription people already pay for that FlowDown can sign in to. Menus and pages list `allCases`: one more
/// provider is one more row. Each one is here because its terms allow it.
enum SubscriptionProvider: String, CaseIterable, Sendable {
    case chatGPT = "chatgpt"

    /// The product's own name, the same in every language.
    var title: String {
        switch self {
        case .chatGPT: "ChatGPT"
        }
    }

    /// Where the person sees and limits what FlowDown may use.
    var usageURL: URL {
        switch self {
        case .chatGPT: URL(string: "https://chatgpt.com/settings/usage")!
        }
    }
}

/// The id a model of a subscription has everywhere in FlowDown (default model, conversations, Shortcuts). It is made of
/// what every device knows, so it is the same on each of them, after signing in again and after a new model list.
struct SubscriptionModelID: Hashable, Sendable {
    static let prefix = "fdmm."

    let accountID: String
    let modelIdentifier: String

    init(accountID: String, modelIdentifier: String) {
        self.accountID = accountID
        self.modelIdentifier = modelIdentifier
    }

    init?(_ id: String) {
        guard id.lowercased().hasPrefix(Self.prefix) else { return nil }
        let parts = id.dropFirst(Self.prefix.count).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        self.init(accountID: String(parts[0]), modelIdentifier: String(parts[1]))
    }

    var id: String { "\(Self.prefix)\(accountID).\(modelIdentifier)" }
}
