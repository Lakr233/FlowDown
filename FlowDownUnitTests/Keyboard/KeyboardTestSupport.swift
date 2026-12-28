@testable import FlowDown
import Foundation
import os
import Security
import Storage
import Testing
import UIKit

// MARK: - Waiting

/// Holds back whoever waits until `signal()`.
final class AsyncLatch: @unchecked Sendable {
    private struct State {
        var isOpen = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.isOpen = true
            let pending = s.waiters
            s.waiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyOpen = state.withLock { s -> Bool in
                if s.isOpen { return true }
                s.waiters.append(continuation)
                return false
            }
            if alreadyOpen {
                continuation.resume()
            }
        }
    }
}

@MainActor
func waitUntil(
    timeout: Duration = .seconds(5),
    condition: @escaping @MainActor () -> Bool,
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

// MARK: - Fakes

/// The app being typed in. `buffer` is what stands before the cursor, of which it hands out the last `contextLimit`
/// characters.
@MainActor
final class MockKeyboardTextProxy: KeyboardTextDocumentProxy {
    var documentIdentifier: UUID? = UUID()
    var buffer: String
    var selectedText: String?
    var contextLimit = Int.max
    var returnKeyType: UIReturnKeyType = .default

    init(_ buffer: String = "") {
        self.buffer = buffer
    }

    var documentContextBeforeInput: String? { buffer.isEmpty ? nil : String(buffer.suffix(contextLimit)) }
    var hasText: Bool { !buffer.isEmpty }

    func insertText(_ text: String) {
        selectedText = nil
        buffer.append(text)
    }

    func deleteBackward() {
        if selectedText != nil {
            selectedText = nil
        } else if !buffer.isEmpty {
            buffer.removeLast()
        }
    }
}

@MainActor
final class MockKeyboardAudioCapture: KeyboardAudioCapturing {
    var onPCMChunk: ((Data, Float) -> Void)?
    var onFailure: ((KeyboardAudioCaptureFailure) -> Void)?
    var onInterrupted: ((KeyboardAudioCaptureFailure) -> Void)?

    var startResult: Result<Void, KeyboardAudioCaptureFailure> = .success(())
    private(set) var startCount = 0

    func attach(to _: UIView) {}

    func startCapture() async -> Result<Void, KeyboardAudioCaptureFailure> {
        startCount += 1
        return startResult
    }

    func stopCapture() {}

    /// The microphone hears `seconds` of sound.
    func hear(seconds: Double) {
        onPCMChunk?(Data(repeating: 0x11, count: Int(seconds * Double(KeyboardWAVRecorder.sampleRate)) * 2), 0.4)
    }
}

/// Stands in for System Voice, a transcription service, and a service for text actions. Gives `answers` one after
/// another, each one after `latch` opens. Like a slow server it does not notice when nobody waits any more.
final class FakeKeyboardService: KeyboardSystemTranscribing, KeyboardTranscribing, KeyboardTextActing, @unchecked Sendable {
    typealias Answer = Result<String, KeyboardServiceFailure>

    private struct State {
        var answers: [Answer] = []
        var latch: AsyncLatch?
        var leavesOutLanguage = false
        var leftOutLatch: AsyncLatch?
        var leftOutCount = 0
        var recordings: [Data?] = []
        var texts: [String] = []
        var accounts: [KeyboardSubscriptionAccount] = []
        var models: [KeyboardTextModel] = []
        var answeredCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var answers: [Answer] {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue } }
    }

    var latch: AsyncLatch? {
        get { state.withLock { $0.latch } }
        set { state.withLock { $0.latch = newValue } }
    }

    /// Whether System Voice has to leave out a language, which it says after `leftOutLatch` opens.
    var leavesOutLanguage: Bool {
        get { state.withLock { $0.leavesOutLanguage } }
        set { state.withLock { $0.leavesOutLanguage = newValue } }
    }

    var leftOutLatch: AsyncLatch? {
        get { state.withLock { $0.leftOutLatch } }
        set { state.withLock { $0.leftOutLatch = newValue } }
    }

    /// How often it was asked for that.
    var leftOutCount: Int { state.withLock { $0.leftOutCount } }

    /// The content of the file at each request.
    var recordings: [Data?] { state.withLock { $0.recordings } }
    var texts: [String] { state.withLock { $0.texts } }
    var accounts: [KeyboardSubscriptionAccount] { state.withLock { $0.accounts } }
    var models: [KeyboardTextModel] { state.withLock { $0.models } }
    var answeredCount: Int { state.withLock { $0.answeredCount } }

    func prepare(_: [Locale]) async {}

    func leavesOutLanguage(of _: [Locale]) async -> Bool {
        state.withLock { $0.leftOutCount += 1 }
        await leftOutLatch?.wait()
        return leavesOutLanguage
    }

    func transcribe(_ recording: URL, in _: [Locale]) async -> Answer {
        state.withLock { $0.recordings.append(try? Data(contentsOf: recording)) }
        return await answer()
    }

    func transcribe(_ recording: URL, using account: KeyboardSubscriptionAccount) async -> Answer {
        state.withLock {
            $0.recordings.append(try? Data(contentsOf: recording))
            $0.accounts.append(account)
        }
        return await answer()
    }

    func edit(_ text: String, instructions _: String, model: KeyboardTextModel) async -> Answer {
        state.withLock {
            $0.texts.append(text)
            $0.models.append(model)
        }
        return await answer()
    }

    private func answer() async -> Answer {
        await latch?.wait()
        return state.withLock {
            $0.answeredCount += 1
            return $0.answers.isEmpty ? .failure(.failed) : $0.answers.removeFirst()
        }
    }
}

final class MockKeyboardKeychainOperations: KeyboardKeychainOperating, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let accessGroup: String?
        let account: String
    }

    private struct State {
        var storage: [Key: Data] = [:]
        var copyMatchingErrorStatus: OSStatus?
        var addCount: Int = 0
        var updateCount: Int = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setCopyMatchingErrorStatus(_ status: OSStatus?) {
        state.withLock { $0.copyMatchingErrorStatus = status }
    }

    func seed(service: String, accessGroup: String?, account: String, data: Data) {
        state.withLock { $0.storage[Key(service: service, accessGroup: accessGroup, account: account)] = data }
    }

    var addCount: Int { state.withLock { $0.addCount } }
    var updateCount: Int { state.withLock { $0.updateCount } }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        let key = Self.key(from: query)
        let (status, data): (OSStatus, Data?) = state.withLock { s in
            if let error = s.copyMatchingErrorStatus {
                return (error, nil)
            }
            guard let found = s.storage[key] else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, found)
        }
        return (status, data as NSData?)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let key = Self.key(from: attributes)
        guard let data = attributes[kSecValueData as String] as? Data else {
            return errSecParam
        }
        return state.withLock { s in
            s.addCount += 1
            if s.storage[key] != nil { return errSecDuplicateItem }
            s.storage[key] = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        let key = Self.key(from: query)
        guard let data = attributes[kSecValueData as String] as? Data else {
            return errSecParam
        }
        return state.withLock { s in
            guard s.storage[key] != nil else { return errSecItemNotFound }
            s.updateCount += 1
            s.storage[key] = data
            return errSecSuccess
        }
    }

    private static func key(from dict: [String: Any]) -> Key {
        Key(
            service: dict[kSecAttrService as String] as? String ?? "",
            accessGroup: dict[kSecAttrAccessGroup as String] as? String,
            account: dict[kSecAttrAccount as String] as? String ?? "",
        )
    }
}

// MARK: - Samples

func makeSampleManagedModelFile(
    objectId: String,
    provider: String,
    email: String = "",
    region: String? = nil,
    models: [ManagedModelFile.Model] = [],
    creation: Date = Date(timeIntervalSince1970: 1_700_000_000),
) -> ManagedModelFile {
    ManagedModelFile(
        objectId: objectId,
        provider: provider,
        account: ManagedModelFile.Account(subject: "sub-\(objectId)", email: email, clientID: "client-1", region: region),
        models: models,
        creation: creation,
    )
}

func makeSampleModel(
    _ identifier: String,
    capabilities: Set<ModelCapabilities> = [],
    isEnabled: Bool = true,
) -> ManagedModelFile.Model {
    ManagedModelFile.Model(
        identifier: identifier,
        name: identifier,
        capabilities: capabilities,
        contextLength: nil,
        isEnabled: isEnabled,
    )
}

func makeSampleStoredCredential(
    provider: String,
    access: String = "token-access",
    refresh: String? = "token-refresh",
    expiresAt: Date = Date.now.addingTimeInterval(3600),
    kwwkExtras: [String: KeyboardJSONValue] = [:],
    includeTokens: Bool = true,
) -> KeyboardStoredCredential {
    let tokens: KeyboardStoredCredential.Tokens? = includeTokens
        ? KeyboardStoredCredential.Tokens(
            access: access,
            refresh: refresh,
            expiresAt: expiresAt,
            earliestRefreshAt: nil,
            scopes: [],
        )
        : nil
    let kwwk: KeyboardOAuthCredentials? = includeTokens
        ? KeyboardOAuthCredentials(
            access: access,
            refresh: refresh ?? "",
            expires: Int64(expiresAt.timeIntervalSince1970 * 1000),
            extras: kwwkExtras,
        )
        : nil
    return KeyboardStoredCredential(
        tokens: tokens,
        idToken: nil,
        clientID: "client-id",
        subject: "sub-id",
        savedAt: .now,
        provider: provider,
        kwwkCredentials: kwwk,
        kwwkStoreID: provider,
    )
}

func makeSampleAccount(
    id: String = "acct-1",
    provider: KeyboardSubscriptionProvider,
    displayName: String? = nil,
    region: String? = nil,
    models: [ManagedModelFile.Model] = [],
) -> KeyboardSubscriptionAccount {
    KeyboardSubscriptionAccount(
        accountID: id,
        provider: provider,
        displayName: displayName ?? provider.title,
        accountLabel: "user@example.com",
        region: region,
        models: models,
    )
}

/// The first model of `account`.
func makeSampleTextModel(_ account: KeyboardSubscriptionAccount) -> KeyboardTextModel {
    .subscription(account.models.first ?? makeSampleModel("model"), account)
}

/// What Tidy and Translate send to the first model of `account`.
func makeSampleRequest(
    account: KeyboardSubscriptionAccount,
    credential: KeyboardStoredCredential,
    token: String = "token",
    text: String = "text",
) throws -> URLRequest {
    let model = account.models.first ?? makeSampleModel("model")
    return try KeyboardTextActionService.buildRequest(
        modelID: model.identifier,
        wire: KeyboardModelRouter.wireProtocol(for: model, of: account.provider, hasKWWKCredentials: credential.kwwkCredentials != nil),
        account: account,
        credential: credential,
        token: token,
        instructions: "instructions",
        text: text,
    )
}
