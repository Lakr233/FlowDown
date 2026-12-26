@testable import FlowDown
import Foundation
import Storage
import Testing

struct ChatGPTIdentityTokenTests {
    private static let now = Date(timeIntervalSince1970: 1_790_000_000)

    private static var claims: [String: Any] {
        ["iss": "https://auth.openai.com", "aud": "oaiapp_1", "sub": "user-1", "nonce": "n", "iat": 1_790_000_000, "exp": 1_790_003_600, "email": "a@example.com"]
    }

    private static func published(_ keys: TestSigningKey...) throws -> [ChatGPTIdentityToken.Key] {
        try ChatGPTIdentityToken.keys(in: JSONSerialization.data(withJSONObject: ["keys": keys.map(\.jwk)]))
    }

    private static func verify(
        _ claims: [String: Any], header: [String: Any] = ["alg": "RS256", "kid": "key-1"], signer: TestSigningKey = .first,
    ) throws -> ChatGPTIdentityToken {
        try verify(signer.token(header: header, claims: claims))
    }

    private static func verify(_ token: String) throws -> ChatGPTIdentityToken {
        try ChatGPTIdentityToken(verifying: token, keys: published(.first), issuer: "https://auth.openai.com", clientID: "oaiapp_1", nonce: "n", now: now)
    }

    @Test
    func aGoodTokenSaysWhoItIs() throws {
        let token = try Self.verify(Self.claims)
        #expect(token.subject == "user-1" && token.email == "a@example.com")

        var several = Self.claims
        several["aud"] = ["other", "oaiapp_1"]
        several["email"] = nil
        let other = try Self.verify(several)
        #expect(other.subject == "user-1" && other.email == nil)
    }

    private static let wrongClaims: [(String, String, ChatGPTIdentityToken.Failure)] = [
        ("iss", "https://auth.openai.com.example.com", .issuer),
        ("aud", "dynamic_agent_client", .audience),
        ("nonce", "other", .nonce),
        ("sub", "", .subject),
        ("exp", "1790003600", .expired),
    ]

    @Test(arguments: wrongClaims)
    func wrongTextClaims(name: String, value: String, failure: ChatGPTIdentityToken.Failure) {
        var claims = Self.claims
        claims[name] = value
        #expect(throws: failure) { try Self.verify(claims) }
        claims[name] = nil
        #expect(throws: failure) { try Self.verify(claims) }
    }

    @Test
    func aClockMayBeFiveSecondsOff() throws {
        var claims = Self.claims
        claims["exp"] = 1_790_000_000 - 4
        _ = try Self.verify(claims)
        claims["exp"] = 1_790_000_000 - 5
        #expect(throws: ChatGPTIdentityToken.Failure.expired) { try Self.verify(claims) }

        claims = Self.claims
        claims["iat"] = 1_790_000_000 + 5
        _ = try Self.verify(claims)
        claims["iat"] = 1_790_000_000 + 6
        #expect(throws: ChatGPTIdentityToken.Failure.issuedLater) { try Self.verify(claims) }
        claims["iat"] = nil
        #expect(throws: ChatGPTIdentityToken.Failure.issuedLater) { try Self.verify(claims) }
    }

    @Test
    func onlyRS256WithAKnownKeyCounts() throws {
        #expect(throws: ChatGPTIdentityToken.Failure.algorithm) { try Self.verify(Self.claims, header: ["alg": "none", "kid": "key-1"]) }
        #expect(throws: ChatGPTIdentityToken.Failure.algorithm) { try Self.verify(Self.claims, header: ["alg": "HS256", "kid": "key-1"]) }
        #expect(throws: ChatGPTIdentityToken.Failure.algorithm) { try Self.verify(Self.claims, header: ["alg": "RS256", "kid": "key-1", "crit": ["b64"]]) }
        #expect(throws: ChatGPTIdentityToken.Failure.key) { try Self.verify(Self.claims, header: ["alg": "RS256"]) }
        #expect(throws: ChatGPTIdentityToken.Failure.key) { try Self.verify(Self.claims, header: ["alg": "RS256", "kid": "key-2"]) }
        // Somebody else's key under the known name.
        #expect(throws: ChatGPTIdentityToken.Failure.signature) { try Self.verify(Self.claims, signer: .second) }

        let good = TestSigningKey.first.token(header: ["alg": "RS256", "kid": "key-1"], claims: Self.claims).split(separator: ".")
        var claims = Self.claims
        claims["sub"] = "somebody-else"
        let forged = TestSigningKey.base64url(try JSONSerialization.data(withJSONObject: claims))
        #expect(throws: ChatGPTIdentityToken.Failure.signature) { try Self.verify("\(good[0]).\(forged).\(good[2])") }
        #expect(throws: ChatGPTIdentityToken.Failure.format) { try Self.verify("\(good[0]).\(good[1])") }
        #expect(throws: ChatGPTIdentityToken.Failure.format) { try Self.verify("") }
    }

    /// RFC 7515, appendix A.2: a key and a signature that were not made by the code under test.
    @Test
    func theExampleOfTheStandardIsVerified() throws {
        let modulus = "ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ"
        let key = ChatGPTIdentityToken.Key(id: "", modulus: TestSigningKey.decoded(modulus), exponent: TestSigningKey.decoded("AQAB"))
        let message = Data("eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ".utf8)
        let signature = TestSigningKey.decoded("cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrBp0igcN_IoypGlUPQGe77Rw")
        #expect(ChatGPTIdentityToken.isSigned(message, signature: signature, by: key))
        #expect(!ChatGPTIdentityToken.isSigned(message + Data([0]), signature: signature, by: key))
    }

    @Test
    func keysForOtherUsesAreLeftOut() throws {
        var encryption = TestSigningKey.first.jwk, otherAlgorithm = encryption, otherKind = encryption, short = encryption
        encryption["use"] = "enc"
        otherAlgorithm["alg"] = "RS512"
        otherKind["kty"] = "EC"
        short["n"] = TestSigningKey.base64url(Data(repeating: 0xFF, count: 128))
        let data = try JSONSerialization.data(withJSONObject: ["keys": [encryption, otherAlgorithm, otherKind, short, TestSigningKey.second.jwk]])
        #expect(try ChatGPTIdentityToken.keys(in: data).map(\.id) == ["key-2"])
        #expect(throws: ChatGPTIdentityToken.Failure.key) { try ChatGPTIdentityToken.keys(in: Data("<html>".utf8)) }
    }
}

struct ChatGPTModelListTests {
    @Test
    func theListKeepsItsOrderAndOnlyWhatIsMeantToBeShown() throws {
        let data = try JSONSerialization.data(withJSONObject: ["models": [
            ["slug": "b", "display_name": "Model B", "visibility": "list", "context_window": 272_000, "input_modalities": ["text", "image"]],
            ["slug": "hidden", "display_name": "Hidden", "visibility": "hide"],
            ["slug": "no-word-about-it", "display_name": "Unknown"],
            ["display_name": "Nameless", "visibility": "list"],
            ["slug": "a", "visibility": "list", "max_context_window": 1_000_000, "input_modalities": ["text", "audio"]],
            ["slug": "b", "display_name": "Twice", "visibility": "list"],
            ["slug": "c", "display_name": "Model C", "visibility": "list"],
        ]])
        let models = try #require(ChatGPTModelList.models(in: data))
        #expect(models == [
            .init(identifier: "b", name: "Model B", capabilities: [.visual, .tool, .developerRole], contextLength: 272_000),
            .init(identifier: "a", name: "a", capabilities: [.tool, .developerRole], contextLength: 1_000_000),
            .init(identifier: "c", name: "Model C", capabilities: [.visual, .tool, .developerRole], contextLength: nil),
        ])
        #expect(ChatGPTModelList.models(in: Data(#"{"object":"list","data":[{"id":"gpt"}]}"#.utf8)) == nil)
        #expect(ChatGPTModelList.models(in: Data("<html>".utf8)) == nil)
    }

    @Test
    func aNewListKeepsTheChoices() {
        func model(_ id: String, name: String = "", isEnabled: Bool = true) -> ManagedModelFile.Model {
            .init(identifier: id, name: name, capabilities: [.tool], contextLength: nil, isEnabled: isEnabled)
        }
        let merged = ChatGPTModelList.merging(
            [model("new"), model("off", name: "Renamed"), model("on")],
            into: [model("on"), model("off", isEnabled: false), model("gone", isEnabled: false)],
        )
        #expect(merged == [model("new"), model("off", name: "Renamed", isEnabled: false), model("on")])
    }
}
