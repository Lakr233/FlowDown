import CryptoKit
import Foundation

public nonisolated enum ModelExchangeAPI {
    public nonisolated static let signatureHeader = "X-FlowDown-Signature"

    public nonisolated static func sign(path: String, privateKey: Curve25519.Signing.PrivateKey) throws -> String {
        try privateKey.signature(for: Data(SHA256.hash(data: Data(path.utf8)))).base64EncodedString()
    }

    public nonisolated static func verify(path: String, signature: String, publicKey: Curve25519.Signing.PublicKey) -> Bool {
        Data(base64Encoded: signature).map { publicKey.isValidSignature($0, for: Data(SHA256.hash(data: Data(path.utf8)))) } ?? false
    }

    public nonisolated static func canonicalPath(from url: URL) -> String {
        let path = url.path.isEmpty ? "/\(url.lastPathComponent)" : url.path
        return url.query.flatMap { $0.isEmpty ? nil : "\(path)?\($0)" } ?? path
    }
}

public nonisolated enum ModelExchangeCapability: String, CaseIterable, Codable, Sendable {
    case audio, visual, tool, developerRole
}

public nonisolated struct ModelExchangePublicKey: Sendable, Equatable, Codable {
    public let signing: Data
    public let agreement: Data

    public nonisolated init(signing: Curve25519.Signing.PublicKey, agreement: Curve25519.KeyAgreement.PublicKey) {
        self.signing = signing.rawRepresentation
        self.agreement = agreement.rawRepresentation
    }

    public nonisolated init?(encoded: String) {
        guard let data = Data(base64Encoded: encoded), data.count == 64 else { return nil }
        signing = data.prefix(32)
        agreement = data.suffix(32)
    }

    public nonisolated var encoded: String { (signing + agreement).base64EncodedString() }
    public nonisolated var signingKey: Curve25519.Signing.PublicKey? { try? .init(rawRepresentation: signing) }
    public nonisolated var agreementKey: Curve25519.KeyAgreement.PublicKey? { try? .init(rawRepresentation: agreement) }
}

public nonisolated struct ModelExchangeKeyPair: Sendable {
    public nonisolated let signing = Curve25519.Signing.PrivateKey()
    public nonisolated let agreement = Curve25519.KeyAgreement.PrivateKey()

    public nonisolated init() {}
    public nonisolated var publicKey: ModelExchangePublicKey { .init(signing: signing.publicKey, agreement: agreement.publicKey) }
    public nonisolated var encodedPublicKey: String { publicKey.encoded }
    public nonisolated func sign(path: String) throws -> String { try ModelExchangeAPI.sign(path: path, privateKey: signing) }
}

public nonisolated struct ModelExchangeSignedRequest: Sendable {
    public nonisolated let url: URL
    public nonisolated let headers: [String: String]
}

public nonisolated struct ModelExchangeRequestBuilder: Sendable {
    public nonisolated let flowdownScheme: String
    public nonisolated let callbackScheme: String
    public nonisolated let keyPair: ModelExchangeKeyPair

    public nonisolated init(flowdownScheme: String = "flowdown", callbackScheme: String, keyPair: ModelExchangeKeyPair) {
        self.flowdownScheme = flowdownScheme
        self.callbackScheme = callbackScheme
        self.keyPair = keyPair
    }

    public nonisolated func makeHandshakeURL() -> URL? { routeComponents([("pk", keyPair.encodedPublicKey), ("callback", callbackScheme)]).url }

    public nonisolated func makeExchangeURL(
        session: String, appName: String, reason: String,
        capabilities: [ModelExchangeCapability], multipleSelection: Bool, timestamp: Date = .init()
    ) throws -> ModelExchangeSignedRequest {
        var components = routeComponents([
            ("session", session), ("app_name", appName), ("reason", reason),
            ("capabilities", capabilities.map(\.rawValue).joined(separator: ",")),
            ("multiple_selection", "\(multipleSelection)"), ("timestamp", "\(Int(timestamp.timeIntervalSince1970))"),
        ])
        guard let unsignedURL = components.url else { throw URLError(.badURL) }
        let signature = try keyPair.sign(path: ModelExchangeAPI.canonicalPath(from: unsignedURL))
        components.queryItems?.append(URLQueryItem(name: "sig", value: signature))
        guard let finalURL = components.url else { throw URLError(.badURL) }
        return .init(url: finalURL, headers: [ModelExchangeAPI.signatureHeader: signature])
    }

    private nonisolated func routeComponents(_ pairs: [(String, String)]) -> URLComponents {
        var components = URLComponents()
        components.scheme = flowdownScheme
        components.host = ModelExchangeURL.routeHost
        components.path = ModelExchangeURL.routePath
        components.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components
    }
}

public nonisolated struct ModelExchangeEncryptedPayload: Codable, Equatable, Sendable {
    public nonisolated let session: String
    public nonisolated let sealed: String
    public nonisolated let ephemeralPublicKey: String

    public nonisolated func encoded() throws -> String { try JSONEncoder().encode(self).base64EncodedString() }
    public nonisolated static func decode(from string: String) throws -> ModelExchangeEncryptedPayload {
        guard let data = Data(base64Encoded: string) else { throw URLError(.cannotDecodeContentData) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

public nonisolated enum ModelExchangeCrypto {
    public nonisolated static func encrypt(_ data: Data, for peer: ModelExchangePublicKey, session: String) throws -> ModelExchangeEncryptedPayload {
        guard let agreementKey = peer.agreementKey else { throw URLError(.cannotDecodeContentData) }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: agreementKey)
        let sealed = try ChaChaPoly.seal(data, using: deriveKey(secret: secret, session: session, recipientSigning: peer.signing))
        return .init(session: session, sealed: sealed.combined.base64EncodedString(), ephemeralPublicKey: ephemeral.publicKey.rawRepresentation.base64EncodedString())
    }

    public nonisolated static func decrypt(_ payload: ModelExchangeEncryptedPayload, with keyPair: ModelExchangeKeyPair) throws -> Data {
        guard let sealedBox = Data(base64Encoded: payload.sealed).flatMap({ try? ChaChaPoly.SealedBox(combined: $0) }),
              let peerKey = Data(base64Encoded: payload.ephemeralPublicKey).flatMap({ try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: $0) })
        else { throw URLError(.cannotDecodeRawData) }
        let secret = try keyPair.agreement.sharedSecretFromKeyAgreement(with: peerKey)
        return try ChaChaPoly.open(sealedBox, using: deriveKey(secret: secret, session: payload.session, recipientSigning: keyPair.publicKey.signing))
    }

    private nonisolated static func deriveKey(secret: SharedSecret, session: String, recipientSigning: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("flowdown-model-exchange\(session)".utf8), sharedInfo: recipientSigning, outputByteCount: 32)
    }
}

public nonisolated enum ModelExchangeURL {
    nonisolated static let routeHost = "models", routePath = "/exchange"

    public nonisolated struct Handshake: Sendable {
        public let publicKey: String
        public let callbackScheme: String
    }

    public nonisolated struct Exchange: Sendable {
        public let session: String
        public let appName: String
        public let reason: String
        public let capabilities: [ModelExchangeCapability]
        public let multipleSelection: Bool
        public let timestamp: Date
        public let signature: String?
    }

    public nonisolated enum Stage: Sendable { case handshake(Handshake), exchange(Exchange), cancelled(session: String?) }

    public nonisolated static func queryParameters(from url: URL) -> [String: String]? {
        URLComponents(url: url, resolvingAgainstBaseURL: false).map { components in
            Dictionary((components.queryItems ?? []).compactMap { item in item.value.map { (item.name.lowercased(), $0) } }, uniquingKeysWith: { first, _ in first })
        }
    }

    public nonisolated static func resolve(_ url: URL) -> Stage? {
        guard url.host?.lowercased() == routeHost, url.path.lowercased() == routePath, let dict = queryParameters(from: url) else { return nil }
        if dict["stage"]?.lowercased() == "cancelled" { return .cancelled(session: dict["session"]) }
        if let pk = dict["pk"], let callback = dict["callback"], !pk.isEmpty, !callback.isEmpty {
            return .handshake(.init(publicKey: pk, callbackScheme: callback))
        }
        guard let session = dict["session"], let appName = dict["app_name"], let reason = dict["reason"],
              let multipleSelection = dict["multiple_selection"].map({ $0.lowercased() == "true" }),
              let timestamp = dict["timestamp"].flatMap({ TimeInterval($0) })
        else { return nil }
        let rawCaps = (dict["capabilities"] ?? "").split(separator: ",")
        let caps = rawCaps.compactMap { ModelExchangeCapability(rawValue: String($0)) }
        guard caps.count == rawCaps.count else { return nil }
        return .exchange(.init(session: session, appName: appName, reason: reason, capabilities: caps, multipleSelection: multipleSelection, timestamp: Date(timeIntervalSince1970: timestamp), signature: dict["sig"]))
    }
}
