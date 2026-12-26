import Foundation

/// `ManagedModels/<objectId>.fdmm`: one account of a subscription someone signed in to, with the models it offers.
///
/// FlowDown keeps it, there is nothing in it to edit by hand. It goes to every device, so it holds no token of any kind:
/// those stay in the Keychain of the device that signed in.
public struct ManagedModelFile: SmallFilePayload {
    public static let kind: SmallFileKind = .managedModel
    /// A file with a higher version is left alone: this version of FlowDown would lose what it does not know.
    public static let currentFormatVersion = 1

    private struct Header: Decodable { let formatVersion: Int }

    public static func isFromNewerVersion(_ data: Data) -> Bool {
        (try? PropertyListDecoder().decode(Header.self, from: data)).map { $0.formatVersion > currentFormatVersion } ?? false
    }

    public struct Account: Codable, Equatable, Hashable, Sendable {
        /// The account's lasting id at the provider (`sub`).
        public var subject: String
        public var email: String
        /// Which FlowDown the provider knows for this account. Not a secret: the account's other devices sign in with it too.
        public var clientID: String

        public init(subject: String, email: String, clientID: String) {
            self.subject = subject
            self.email = email
            self.clientID = clientID
        }
    }

    public struct Model: Codable, Equatable, Hashable, Sendable {
        /// The provider's name for the model in requests.
        public var identifier: String
        public var name: String
        public var capabilities: Set<ModelCapabilities>
        /// In tokens, nil when the provider does not say.
        public var contextLength: Int?
        public var isEnabled: Bool

        enum CodingKeys: String, CodingKey { case identifier, name, capabilities, contextLength, isEnabled }

        public init(identifier: String, name: String, capabilities: Set<ModelCapabilities>, contextLength: Int?, isEnabled: Bool = true) {
            self.identifier = identifier
            self.name = name
            self.capabilities = capabilities
            self.contextLength = contextLength
            self.isEnabled = isEnabled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            identifier = try c.decode(String.self, forKey: .identifier)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
            capabilities = Set((try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []).compactMap(ModelCapabilities.init(rawValue:)))
            contextLength = try c.decodeIfPresent(Int.self, forKey: .contextLength)
            isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(identifier, forKey: .identifier)
            try c.encode(name, forKey: .name)
            try c.encode(capabilities.map(\.rawValue).sorted(), forKey: .capabilities)
            try c.encodeIfPresent(contextLength, forKey: .contextLength)
            try c.encode(isEnabled, forKey: .isEnabled)
        }
    }

    public var formatVersion: Int
    public var objectId: String
    /// Whose subscription it is, such as `chatgpt`. A newer FlowDown may know more of them than this one.
    public var provider: String
    public var account: Account
    /// In the provider's order.
    public var models: [Model]
    public var creation: Date
    public var modified: Date
    public var modifiedMs: Int64?

    public var fileObjectId: String { objectId }
    public var effectiveModifiedMs: Int64 { modifiedMs ?? ConversationTimestamp.milliseconds(of: modified) }

    enum CodingKeys: String, CodingKey { case formatVersion, objectId, provider, account, models, creation, modified, modifiedMs }

    public init(objectId: String = UUID().uuidString, provider: String, account: Account, models: [Model], creation: Date = .now) {
        formatVersion = Self.currentFormatVersion
        self.objectId = objectId
        self.provider = provider
        self.account = account
        self.models = models
        self.creation = creation
        modified = creation
        modifiedMs = ConversationTimestamp.milliseconds(of: creation)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        guard formatVersion <= Self.currentFormatVersion else {
            throw DecodingError.dataCorruptedError(forKey: .formatVersion, in: c, debugDescription: "written by a newer version")
        }
        objectId = try c.decode(String.self, forKey: .objectId)
        provider = try c.decode(String.self, forKey: .provider)
        account = try c.decode(Account.self, forKey: .account)
        models = try c.decode([Model].self, forKey: .models)
        creation = try c.decode(Date.self, forKey: .creation)
        modified = try c.decode(Date.self, forKey: .modified)
        modifiedMs = try c.decodeIfPresent(Int64.self, forKey: .modifiedMs)
    }
}
