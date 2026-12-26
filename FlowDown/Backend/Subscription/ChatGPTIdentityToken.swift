import Foundation
import Security

/// Who signed in, taken from an ID token whose signature and claims were checked.
struct ChatGPTIdentityToken: Equatable, Sendable {
    let subject: String
    /// OpenAI may leave it out.
    let email: String?

    enum Failure: String, Error { case format, algorithm, key, signature, issuer, audience, expired, issuedLater, nonce, subject }

    /// One of the provider's public keys.
    struct Key: Equatable, Sendable {
        let id: String
        let modulus, exponent: Data
    }

    /// Seconds a clock may be off.
    private static let tolerance: TimeInterval = 5

    /// Throws `Failure.key` when none of `keys` is the one that signed: the provider may have a new one.
    init(verifying token: String, keys: [Key], issuer: String, clientID: String, nonce: String, now: Date) throws {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let header = Self.json(parts[0]), let claims = Self.json(parts[1]), let signature = Self.decoded(parts[2]) else { throw Failure.format }
        guard header["alg"] as? String == "RS256", header["crit"] == nil else { throw Failure.algorithm }
        guard let keyID = header["kid"] as? String, let key = keys.first(where: { $0.id == keyID }) else { throw Failure.key }
        guard Self.isSigned(Data("\(parts[0]).\(parts[1])".utf8), signature: signature, by: key) else { throw Failure.signature }

        guard claims["iss"] as? String == issuer else { throw Failure.issuer }
        let audiences = claims["aud"] as? [String] ?? [claims["aud"] as? String].compactMap(\.self)
        guard audiences.contains(clientID) else { throw Failure.audience }
        let time = now.timeIntervalSince1970
        guard let expires = claims["exp"] as? Double, expires > time - Self.tolerance else { throw Failure.expired }
        guard let issued = claims["iat"] as? Double, issued <= time + Self.tolerance else { throw Failure.issuedLater }
        guard claims["nonce"] as? String == nonce else { throw Failure.nonce }
        guard let subject = claims["sub"] as? String, !subject.isEmpty else { throw Failure.subject }
        self.subject = subject
        email = (claims["email"] as? String)?.nilIfEmpty
    }

    /// The keys of a JWKS that can sign with RS256.
    static func keys(in jwks: Data) throws -> [Key] {
        guard let body = try? JSONSerialization.jsonObject(with: jwks) as? [String: Any], let keys = body["keys"] as? [[String: Any]] else { throw Failure.key }
        return keys.compactMap { key in
            guard key["kty"] as? String == "RSA", key["use"] as? String ?? "sig" == "sig", key["alg"] as? String ?? "RS256" == "RS256",
                  let id = key["kid"] as? String, let modulus = (key["n"] as? String).flatMap(decoded), let exponent = (key["e"] as? String).flatMap(decoded),
                  modulus.count >= 256
            else { return nil }
            return Key(id: id, modulus: modulus, exponent: exponent)
        }
    }

    static func isSigned(_ message: Data, signature: Data, by key: Key) -> Bool {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        // `RSAPublicKey` of RFC 8017: a sequence of the two numbers.
        let encoded = der(tag: 0x30, der(number: key.modulus) + der(number: key.exponent))
        guard let publicKey = SecKeyCreateWithData(encoded as CFData, attributes, nil) else { return false }
        return SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil)
    }

    private static func der(number: Data) -> Data {
        let digits = Data(number.drop { $0 == 0 })
        // A leading bit that is set would make it negative.
        return der(tag: 0x02, (digits.first ?? 0x80) >= 0x80 ? Data([0]) + digits : digits)
    }

    private static func der(tag: UInt8, _ content: Data) -> Data {
        guard content.count >= 0x80 else { return Data([tag, UInt8(content.count)]) + content }
        let length = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0.drop { $0 == 0 }) }
        return Data([tag, 0x80 | UInt8(length.count)]) + length + content
    }

    private static func json(_ part: Substring) -> [String: Any]? {
        decoded(part).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static func decoded(_ text: some StringProtocol) -> Data? {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}
