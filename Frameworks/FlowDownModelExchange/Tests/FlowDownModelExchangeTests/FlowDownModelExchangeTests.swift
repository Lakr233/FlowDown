@testable import FlowDownModelExchange
import Foundation
import Testing

@Test func publicKeyRoundTrip() throws {
    let keyPair = ModelExchangeKeyPair()
    let restored = try #require(ModelExchangePublicKey(encoded: keyPair.encodedPublicKey))
    #expect(restored.signing == keyPair.publicKey.signing && restored.agreement == keyPair.publicKey.agreement)
}

@Test func signedRequestVerifies() throws {
    let keyPair = ModelExchangeKeyPair()
    let request = try ModelExchangeRequestBuilder(callbackScheme: "thirdparty", keyPair: keyPair).makeExchangeURL(
        session: "session-1", appName: "Tester", reason: "Need a model",
        capabilities: [.audio, .developerRole], multipleSelection: false, timestamp: Date(timeIntervalSince1970: 1_700_000_000)
    )
    var components = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
    components.queryItems = components.queryItems?.filter { $0.name != "sig" }
    let path = try ModelExchangeAPI.canonicalPath(from: #require(components.url))
    let signature = try #require(request.headers[ModelExchangeAPI.signatureHeader])
    #expect(try ModelExchangeAPI.verify(path: path, signature: signature, publicKey: #require(keyPair.publicKey.signingKey)))
}

@Test func encryptDecryptRoundTrip() throws {
    let requester = ModelExchangeKeyPair()
    let plain = Data("super-secret-model".utf8)
    let payload = try ModelExchangeCrypto.encrypt(plain, for: requester.publicKey, session: "session-abc")
    let decoded = try ModelExchangeEncryptedPayload.decode(from: payload.encoded())
    #expect(try ModelExchangeCrypto.decrypt(decoded, with: requester) == plain)
}

@Test func resolve_duplicateQueryKeys_keepsFirstValue() throws {
    let exchangeURL = try #require(URL(string: "flowdown://models/exchange?session=a&session=b&app_name=x&reason=y&multiple_selection=false&timestamp=1"))
    if case let .exchange(exchange) = ModelExchangeURL.resolve(exchangeURL) {
        #expect(exchange.session == "a")
    } else { Issue.record("Expected an exchange stage") }

    let handshakeURL = try #require(URL(string: "flowdown://models/exchange?pk=a&PK=b&callback=c"))
    if case let .handshake(handshake) = ModelExchangeURL.resolve(handshakeURL) {
        #expect(handshake.publicKey == "a" && handshake.callbackScheme == "c")
    } else { Issue.record("Expected a handshake stage") }
}
