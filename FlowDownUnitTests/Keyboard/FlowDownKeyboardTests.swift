import AVFAudio
import CryptoKit
@testable import FlowDown
import Foundation
import KWWKAI
import os
import Security
import Speech
import Storage
import Testing
import UIKit

private final class AsyncLatch: @unchecked Sendable {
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
private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @escaping @MainActor () -> Bool,
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@MainActor
private func isEffectivelyHidden(_ view: UIView, inside root: UIView) -> Bool {
    var cursor: UIView? = view
    while let current = cursor {
        if current.isHidden { return true }
        if current === root { break }
        cursor = current.superview
    }
    return false
}

@MainActor
private final class MockKeyboardTextProxy: KeyboardTextDocumentProxy {
    var buffer: String = ""
    var selectedText: String?
    var returnKeyType: UIReturnKeyType = .default
    private(set) var insertedTexts: [String] = []
    private(set) var deleteBackwardCount: Int = 0

    var documentContextBeforeInput: String? { buffer.isEmpty ? nil : buffer }
    var hasText: Bool { !buffer.isEmpty }

    func insertText(_ text: String) {
        insertedTexts.append(text)
        buffer.append(text)
    }

    func deleteBackward() {
        deleteBackwardCount += 1
        guard !buffer.isEmpty else { return }
        buffer.removeLast()
    }
}

@MainActor
private final class MockKeyboardAudioCapture: KeyboardAudioCapturing {
    var onPCMChunk: ((Data, Float) -> Void)?
    var onFailure: ((KeyboardAudioCaptureFailure) -> Void)?
    var onInterrupted: ((KeyboardAudioCaptureFailure) -> Void)?

    var startResult: Result<Void, KeyboardAudioCaptureFailure> = .success(())
    private(set) var attachCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func attach(to _: UIView) {
        attachCount += 1
    }

    func startCapture() async -> Result<Void, KeyboardAudioCaptureFailure> {
        startCount += 1
        return startResult
    }

    func stopCapture() {
        stopCount += 1
    }
}

private final class MockKeyboardSpeechTranscriber: KeyboardSpeechTranscribing, @unchecked Sendable {
    var finalTextToReturn: String = "raw dictated text"
    var startError: Error?
    var onStartCompleted: (@Sendable () -> Void)?
    var onFinishEntered: (@Sendable () -> Void)?
    var finishWaitLatch: AsyncLatch?
    private let counts = OSAllocatedUnfairLock(initialState: (finish: 0, cancel: 0))

    var finishCallCount: Int { counts.withLock { $0.finish } }
    var cancelCallCount: Int { counts.withLock { $0.cancel } }

    func start(
        locale _: Locale,
        onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void,
    ) async throws {
        if let startError { throw startError }
        onUpdate(SpeechTranscriptUpdate(stableText: finalTextToReturn, volatileText: ""))
        onStartCompleted?()
    }

    func appendPCM16(_: Data, sampleRate _: Double) {}

    func appendAudioBuffer(_: AVAudioPCMBuffer) {}

    func finish() async -> String {
        counts.withLock { $0.finish += 1 }
        onFinishEntered?()
        if let finishWaitLatch {
            await finishWaitLatch.wait()
        }
        return finalTextToReturn
    }

    func cancel() async {
        counts.withLock { $0.cancel += 1 }
    }
}

private final class MockKeyboardPolishService: KeyboardPolishServing, @unchecked Sendable {
    var outcome: KeyboardPolishOutcome = .polished("Polished output.")
    var delayNanoseconds: UInt64 = 0
    var onPolishEntered: (@Sendable () -> Void)?
    var polishWaitLatch: AsyncLatch?

    func polish(
        rawTranscript _: String,
        wavAudioData _: Data?,
        audioDurationSeconds _: TimeInterval,
        account _: KeyboardSubscriptionAccount,
    ) async -> KeyboardPolishOutcome {
        onPolishEntered?()
        if let polishWaitLatch {
            await polishWaitLatch.wait()
        }
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return outcome
    }
}

private final class MockKeyboardKeychainOperations: KeyboardKeychainOperating, @unchecked Sendable {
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

private func makeSampleManagedModelFile(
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

private func makeSampleModel(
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

private func makeSampleStoredCredential(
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

private func makeSampleAccount(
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
        processingMode: KeyboardModelRouter.preferredProcessingMode(for: provider, models: models),
    )
}

@Suite(.serialized)
struct FlowDownKeyboardTests {
    // MARK: - 1. Constant Height Stability (0 pt variance)

    @Test
    @MainActor
    func `keyboard view locks strictly to 272 pt portrait and 216 pt compact across all 7 states, drawer, 10-line preview, error banner, and XXXL Dynamic Type`() {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        let keyboardView = FlowDownKeyboardView(isCompactHeight: false)
        keyboardView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(keyboardView)
        NSLayoutConstraint.activate([
            keyboardView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            keyboardView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            keyboardView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])

        let originalConstraint = keyboardView.rootHeightConstraint
        #expect(originalConstraint?.priority == UILayoutPriority(999))
        #expect(originalConstraint?.constant == KeyboardLayoutMetrics.portraitTotalHeight)

        let googleAccount = makeSampleAccount(id: "g-1", provider: .googleAIUltra)
        let claudeAccount = makeSampleAccount(id: "c-1", provider: .claude)
        let options: [KeyboardSubscriptionOption] = [
            .systemVoice,
            .subscription(googleAccount),
            .subscription(claudeAccount),
        ]

        let tenLineText = (1 ... 10).map { "Line \($0) of continuous live dictation preview text." }.joined(separator: "\n")

        func assertMeasuredHeight(_ expected: CGFloat, context: String) {
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let fitted = keyboardView.systemLayoutSizeFitting(
                CGSize(width: 393, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel,
            )
            #expect(keyboardView.bounds.height == expected, "bounds mismatch in \(context): \(keyboardView.bounds.height)")
            #expect(fitted.height == expected, "fitted mismatch in \(context): \(fitted.height)")
            #expect(keyboardView.intrinsicContentSize.height == expected, "intrinsic mismatch in \(context)")
            #expect(keyboardView.rootHeightConstraint === originalConstraint, "height constraint must never be swapped")
        }

        let stateSnapshots: [(String, KeyboardViewSnapshot)] = [
            ("ready", KeyboardViewSnapshot(visualState: .ready, selectedOption: .systemVoice, availableOptions: options)),
            ("ready-notice", KeyboardViewSnapshot(
                visualState: .ready,
                selectedOption: .subscription(claudeAccount),
                availableOptions: options,
                statusNotice: "Timed out, original text inserted",
            )),
            ("recording-10-lines", KeyboardViewSnapshot(
                visualState: .recording,
                selectedOption: .subscription(googleAccount),
                availableOptions: options,
                stableTranscript: tenLineText,
                volatileTranscript: " and trailing volatile phrase...",
                recordingSeconds: 42,
                audioLevel: 0.72,
            )),
            ("polishing", KeyboardViewSnapshot(
                visualState: .polishing,
                selectedOption: .subscription(claudeAccount),
                availableOptions: options,
                stableTranscript: tenLineText,
            )),
            ("done", KeyboardViewSnapshot(
                visualState: .done,
                selectedOption: .subscription(claudeAccount),
                availableOptions: options,
                lastInsertion: KeyboardLastInsertion(
                    rawText: "raw text",
                    polishedText: "Polished text.",
                    subscriptionName: "Claude",
                    isShowingRaw: false,
                ),
            )),
            ("noaccess", KeyboardViewSnapshot(
                visualState: .noaccess,
                selectedOption: .systemVoice,
                availableOptions: options,
                needsInputModeSwitchKey: true,
            )),
            ("fallback", KeyboardViewSnapshot(
                visualState: .fallback,
                selectedOption: .systemVoice,
                availableOptions: options,
                fallbackReason: .lockdownOrUnavailable,
            )),
            ("recover", KeyboardViewSnapshot(
                visualState: .recover,
                selectedOption: .systemVoice,
                availableOptions: options,
                recoveryDraft: KeyboardRecoveryDraft(
                    text: "Recovered voice draft from earlier session",
                    createdAt: .now,
                    source: .interruptedRecording,
                    wavFileName: "recovery.wav",
                ),
            )),
            ("drawer-open", KeyboardViewSnapshot(
                visualState: .ready,
                selectedOption: .subscription(googleAccount),
                availableOptions: options,
                isSubscriptionDrawerOpen: true,
            )),
        ]

        // Portrait 272 pt across every state and Accessibility XXXL Dynamic Type.
        for (name, snapshot) in stateSnapshots {
            keyboardView.apply(snapshot: snapshot)
            assertMeasuredHeight(272, context: "portrait-\(name)")
        }

        keyboardView.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        for (name, snapshot) in stateSnapshots {
            keyboardView.apply(snapshot: snapshot)
            assertMeasuredHeight(272, context: "portrait-AX3XL-\(name)")
        }
        keyboardView.traitOverrides.preferredContentSizeCategory = .large

        // Compact / Landscape 216 pt across every state.
        keyboardView.updateCompactHeight(true)
        for (name, snapshot) in stateSnapshots {
            keyboardView.apply(snapshot: snapshot)
            assertMeasuredHeight(216, context: "compact-\(name)")
        }

        // Switching back to portrait restores 272 pt cleanly.
        keyboardView.updateCompactHeight(false)
        keyboardView.apply(snapshot: stateSnapshots[0].1)
        assertMeasuredHeight(272, context: "portrait-restored")
    }

    // MARK: - 2. Audio Capture Watchdog, WAV Recovery, Memory Gate & Fallback

    @Test
    func `watchdog policy enforces 3s dead-man stop, 1.5s wall-clock jump, and 3s vs 8s Bluetooth handshake timeout`() {
        #expect(AudioCaptureWatchdogPolicy.handshakeTimeout(isBluetoothRoute: false) == 3.0)
        #expect(AudioCaptureWatchdogPolicy.handshakeTimeout(isBluetoothRoute: true) == 8.0)

        #expect(!AudioCaptureWatchdogPolicy.shouldTriggerDeadManStop(lastHeartbeatMs: 10_000, nowMs: 12_999))
        #expect(!AudioCaptureWatchdogPolicy.shouldTriggerDeadManStop(lastHeartbeatMs: 10_000, nowMs: 13_000))
        #expect(AudioCaptureWatchdogPolicy.shouldTriggerDeadManStop(lastHeartbeatMs: 10_000, nowMs: 13_001))

        #expect(!AudioCaptureWatchdogPolicy.detectedWallClockJump(expectedDelta: 1.0, actualWallDelta: 2.4))
        #expect(AudioCaptureWatchdogPolicy.detectedWallClockJump(expectedDelta: 1.0, actualWallDelta: 2.6))
        #expect(AudioCaptureWatchdogPolicy.detectedWallClockJump(expectedDelta: 1.0, actualWallDelta: -1.0))
    }

    @Test
    func `WAV recorder patches RIFF header incrementally and recovery store loads, expires, and clears drafts`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-wav-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeyboardRecoveryStore(directoryURL: dir)
        let wavURL = try #require(store.recoveryWAVURL)
        let recorder = try KeyboardWAVRecorder(fileURL: wavURL, patchIntervalSeconds: 0.0)

        // Append two 1600-byte (50 ms at 16 kHz Int16) chunks and verify header patched before finish().
        var loudSamples = Data(capacity: 1600)
        for i in 0 ..< 800 {
            var sample = Int16(i.isMultiple(of: 2) ? 12_000 : -12_000).littleEndian
            withUnsafeBytes(of: &sample) { loudSamples.append(contentsOf: $0) }
        }
        let silentSamples = Data(count: 1600)

        #expect(KeyboardWAVRecorder.normalizedLevel(forPCM16: silentSamples) == 0)
        #expect(KeyboardWAVRecorder.normalizedLevel(forPCM16: loudSamples) > 0.5)

        recorder.appendPCM16(loudSamples)
        let midDiskData = try Data(contentsOf: wavURL)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: midDiskData) == 1600)

        recorder.appendPCM16(silentSamples)
        recorder.finish()
        let finalDiskData = try Data(contentsOf: wavURL)
        #expect(finalDiskData.count == KeyboardWAVRecorder.headerByteCount + 3200)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: finalDiskData) == 3200)
        #expect(abs(recorder.recordedDurationSeconds - 0.1) < 0.001)

        store.saveLiveRecoveryText("Interrupted voice note")
        let recovered = try #require(store.loadPendingDraft(now: .now))
        #expect(recovered.source == .interruptedRecording)
        #expect(recovered.text == "Interrupted voice note")
        #expect(recovered.wavFileName == "recovery.wav")

        // Main-app fallback transcript takes priority when fresh and expires after 30 minutes.
        let now = Date()
        store.saveFallbackTranscript("Recorded in main app", now: now)
        let fallback = try #require(store.loadPendingDraft(now: now.addingTimeInterval(60)))
        #expect(fallback.source == .mainAppFallback)
        #expect(fallback.text == "Recorded in main app")

        // After 31 minutes fallback expires and falls back to recovery draft; after 25 hours recovery expires too.
        let afterFallbackExpiry = try #require(store.loadPendingDraft(now: now.addingTimeInterval(31 * 60)))
        #expect(afterFallbackExpiry.source == .interruptedRecording)
        #expect(store.loadPendingDraft(now: now.addingTimeInterval(25 * 3600)) == nil)

        store.saveLiveRecoveryText("Will be cleared")
        store.clearRecoveryArtifacts()
        #expect(store.loadPendingDraft() == nil)
    }

    @Test
    func `memory gate enforces 32 MB cold and 24 MB warm thresholds`() {
        let coldLow = KeyboardMemoryGate { 31 * 1024 * 1024 }
        #expect(coldLow.check(webViewLoaded: false) == .insufficientMemory(
            availableBytes: 31 * 1024 * 1024,
            requiredBytes: 32 * 1024 * 1024,
        ))
        #expect(coldLow.check(webViewLoaded: true).isAllowed)

        let warmLow = KeyboardMemoryGate { 20 * 1024 * 1024 }
        #expect(!warmLow.check(webViewLoaded: true).isAllowed)

        let ample = KeyboardMemoryGate { 64 * 1024 * 1024 }
        #expect(ample.check(webViewLoaded: false).isAllowed)
        #expect(ample.check(webViewLoaded: true).isAllowed)
    }

    @Test
    @MainActor
    func `coordinator enters inline fallback state on low memory or Lockdown Mode failure`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-coord-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "fd-kb-coord-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let proxy = MockKeyboardTextProxy()
        let audio = MockKeyboardAudioCapture()
        audio.startResult = .failure(.insufficientMemory(availableBytes: 18_000_000, requiredBytes: 32_000_000))
        let stt = MockKeyboardSpeechTranscriber()
        let polish = MockKeyboardPolishService()
        let view = FlowDownKeyboardView()
        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: audio,
            speechTranscriber: stt,
            polishService: polish,
            recoveryStore: KeyboardRecoveryStore(directoryURL: dir),
            credentialStore: KeyboardMemoryCredentialStore(),
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: proxy,
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()
        #expect(coordinator.stateMachine.snapshot.visualState == .ready)

        view.callbacks.onMicTap()
        try await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.stateMachine.snapshot.visualState == .fallback)
        #expect(coordinator.stateMachine.snapshot.fallbackReason == .lowMemory)

        // Reset and verify Lockdown Mode failure maps cleanly to .lockdownOrUnavailable.
        coordinator.stateMachine.cancelRecording()
        audio.startResult = .failure(.lockdownOrUnavailable)
        view.callbacks.onMicTap()
        try await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.stateMachine.snapshot.visualState == .fallback)
        #expect(coordinator.stateMachine.snapshot.fallbackReason == .lockdownOrUnavailable)
    }

    // MARK: - 3. Credential Wire Compatibility, 14-Provider Filtering & Auto-Best-Model Routing

    @Test
    func `KeyboardStoredCredential round-trips main-app SubscriptionCredential JSON without linking KWWKAI`() throws {
        let kwwk = OAuthCredentials(
            access: "access-xyz",
            refresh: "refresh-abc",
            expires: Int64(Date(timeIntervalSince1970: 1_800_000_000).timeIntervalSince1970 * 1000),
            extras: [
                "endpoint": .string("https://api.individual.githubcopilot.com"),
                "project": .string("proj-42"),
                "nested": .object(["count": .int(3), "ok": .bool(true)]),
            ],
        )
        let mainCredential = SubscriptionCredential(
            kwwk: kwwk,
            provider: .googleAIUltra,
            storeID: "google-ai-ultra",
            subject: "subject-123",
        )
        let encodedFromMain = try JSONEncoder().encode(mainCredential)
        let decodedInKeyboard = try JSONDecoder().decode(KeyboardStoredCredential.self, from: encodedFromMain)

        #expect(decodedInKeyboard.resolvedProvider == .googleAIUltra)
        #expect(decodedInKeyboard.tokens?.access == "access-xyz")
        #expect(decodedInKeyboard.tokens?.refresh == "refresh-abc")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["endpoint"]?.stringValue == "https://api.individual.githubcopilot.com")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["project"]?.stringValue == "proj-42")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["nested"]?.objectValue?["count"]?.intValue == 3)

        // Re-encode from keyboard after renewal and decode back into main-app SubscriptionCredential.
        let renewedKeyboard = decodedInKeyboard.renewed(with: KeyboardOAuthCredentials(
            access: "rotated-access",
            refresh: "rotated-refresh",
            expires: Int64(Date(timeIntervalSince1970: 1_800_003_600).timeIntervalSince1970 * 1000),
            extras: decodedInKeyboard.kwwkCredentials?.extras ?? [:],
        ))
        let encodedFromKeyboard = try JSONEncoder().encode(renewedKeyboard)
        let decodedBackInMain = try JSONDecoder().decode(SubscriptionCredential.self, from: encodedFromKeyboard)
        #expect(decodedBackInMain.tokens?.access == "rotated-access")
        #expect(decodedBackInMain.tokens?.refresh == "rotated-refresh")
        #expect(decodedBackInMain.kwwkCredentials?.extras["project"] == .string("proj-42"))
    }

    @Test
    func `subscription scanner includes exactly the 14 lightweight HTTP providers and excludes Cursor, Devin, Kiro, Qoder, unsigned, expired, and locked accounts`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeyboardMemoryCredentialStore()
        var creationSeconds: TimeInterval = 1_700_000_000

        func writeAccount(
            id: String,
            provider: String,
            email: String = "",
            region: String? = nil,
            saveSignedIn: Bool,
            expired: Bool = false,
        ) throws {
            creationSeconds += 1
            let file = makeSampleManagedModelFile(
                objectId: id,
                provider: provider,
                email: email,
                region: region,
                creation: Date(timeIntervalSince1970: creationSeconds),
            )
            let data = try file.encode()
            try data.write(to: dir.appendingPathComponent("\(id).\(SmallFileKind.managedModel.fileExtension)"))
            if saveSignedIn {
                try store.save(makeSampleStoredCredential(provider: provider, includeTokens: !expired), for: id)
            }
        }

        // All 14 allowed providers (signed in)
        for provider in KeyboardSubscriptionProvider.allCases {
            try writeAccount(id: "ok-\(provider.rawValue)", provider: provider.rawValue, email: "\(provider.rawValue)@example.com", saveSignedIn: true)
        }
        // Excluded heavy agent providers (even though signed in!)
        for excluded in ["cursor", "devin", "kiro", "qoder"] {
            try writeAccount(id: "excluded-\(excluded)", provider: excluded, email: "\(excluded)@example.com", saveSignedIn: true)
        }
        // Unsigned and expired accounts on allowed providers
        try writeAccount(id: "unsigned-claude", provider: "anthropic", email: "unsigned@example.com", saveSignedIn: false)
        try writeAccount(id: "expired-chatgpt", provider: "chatgpt", email: "expired@example.com", saveSignedIn: true, expired: true)

        let scan = KeyboardSubscriptionScanner.scanAccounts(directory: dir, credentialStore: store)
        #expect(!scan.hasLockedCredentials)
        #expect(scan.accounts.count == 14)
        #expect(Set(scan.accounts.map(\.provider)) == Set(KeyboardSubscriptionProvider.allCases))
        #expect(!scan.accounts.contains { $0.accountID.hasPrefix("excluded-") })
        #expect(!scan.accounts.contains { $0.accountID == "unsigned-claude" || $0.accountID == "expired-chatgpt" })

        // Verify locked Keychain reports hasLockedCredentials cleanly without throwing.
        store.setReadError(.deviceLocked)
        let lockedScan = KeyboardSubscriptionScanner.scanAccounts(directory: dir, credentialStore: store)
        #expect(lockedScan.accounts.isEmpty)
        #expect(lockedScan.hasLockedCredentials)
        #expect(lockedScan.allOptions == [.systemVoice])
    }

    @Test
    func `multi-account hostLabel disambiguates duplicate providers by email, region, or short ID`() {
        let claudeA = makeSampleManagedModelFile(objectId: "aaaa1111", provider: "anthropic", email: "alice@example.com")
        let claudeB = makeSampleManagedModelFile(objectId: "bbbb2222", provider: "anthropic", email: "bob@example.com")
        let claudeDup = makeSampleManagedModelFile(objectId: "cccc3333", provider: "anthropic", email: "alice@example.com")
        let kimiCN = makeSampleManagedModelFile(objectId: "dddd4444", provider: "kimi-code", region: "china")
        let kimiGlobal = makeSampleManagedModelFile(objectId: "eeee5555", provider: "kimi-code", region: "global")
        let singleChatGPT = makeSampleManagedModelFile(objectId: "ffff6666", provider: "chatgpt", email: "solo@example.com")

        let all = [claudeA, claudeB, claudeDup, kimiCN, kimiGlobal, singleChatGPT]

        #expect(KeyboardSubscriptionScanner.hostLabel(for: singleChatGPT, among: all, provider: .chatGPT) == "ChatGPT")
        #expect(KeyboardSubscriptionScanner.hostLabel(for: claudeB, among: all, provider: .claude) == "Claude (bob@example.com)")
        #expect(KeyboardSubscriptionScanner.hostLabel(for: claudeA, among: all, provider: .claude) == "Claude (alice@example.com #aaaa)")
        #expect(KeyboardSubscriptionScanner.hostLabel(for: claudeDup, among: all, provider: .claude) == "Claude (alice@example.com #cccc)")
        let cnLabel = KeyboardSubscriptionScanner.hostLabel(for: kimiCN, among: all, provider: .kimiCode)
        let globalLabel = KeyboardSubscriptionScanner.hostLabel(for: kimiGlobal, among: all, provider: .kimiCode)
        #expect(cnLabel != globalLabel)
        #expect(cnLabel.hasPrefix("Kimi Code ("))
        #expect(globalLabel.hasPrefix("Kimi Code ("))
    }

    @Test
    func `auto-best-model router selects native audio for Google AI Ultra and audio-capable OpenRouter and fast text polish for text providers`() {
        let googleAccount = makeSampleAccount(
            provider: .googleAIUltra,
            models: [
                makeSampleModel("gemini-3.5-pro"),
                makeSampleModel("gemini-3.5-flash-lite"),
            ],
        )
        let googleAudioPlan = KeyboardModelRouter.selectPlan(for: googleAccount, audioByteCount: 160_000, audioDurationSeconds: 5)
        #expect(googleAudioPlan.usesNativeAudio)
        #expect(googleAudioPlan.wireProtocol == .googleInteractions)
        #expect(googleAudioPlan.modelIdentifier == "gemini-3.5-flash-lite")

        // Exceeding 90 s or 3.5 MB automatically falls back to text polish without exposing any user knob.
        let googleLongPlan = KeyboardModelRouter.selectPlan(for: googleAccount, audioByteCount: 160_000, audioDurationSeconds: 95)
        #expect(!googleLongPlan.usesNativeAudio)
        let googleLargePlan = KeyboardModelRouter.selectPlan(for: googleAccount, audioByteCount: 3_600_000, audioDurationSeconds: 45)
        #expect(!googleLargePlan.usesNativeAudio)

        // OpenRouter with audio-capable model uses native audio; text-only OpenRouter uses text polish.
        let orAudioAccount = makeSampleAccount(
            provider: .openRouter,
            models: [
                makeSampleModel("google/gemini-2.5-flash", capabilities: [.auditory]),
            ],
        )
        let orAudioPlan = KeyboardModelRouter.selectPlan(for: orAudioAccount, audioByteCount: 80_000, audioDurationSeconds: 2.5)
        #expect(orAudioPlan.usesNativeAudio)
        #expect(orAudioPlan.wireProtocol == .openAIChatCompletions)
        #expect(orAudioPlan.modelIdentifier == "google/gemini-2.5-flash")

        let orTextAccount = makeSampleAccount(
            provider: .openRouter,
            models: [
                makeSampleModel("anthropic/claude-haiku-4.5"),
            ],
        )
        let orTextPlan = KeyboardModelRouter.selectPlan(for: orTextAccount, audioByteCount: 80_000, audioDurationSeconds: 2.5)
        #expect(!orTextPlan.usesNativeAudio)
        #expect(orTextPlan.modelIdentifier == "anthropic/claude-haiku-4.5")

        // Claude picks Haiku over Opus; ChatGPT picks nano/mini on Responses API; Kimi Code picks k3.2-flash.
        let claudeAccount = makeSampleAccount(
            provider: .claude,
            models: [
                makeSampleModel("claude-opus-4-6"),
                makeSampleModel("claude-haiku-4-5"),
            ],
        )
        let claudePlan = KeyboardModelRouter.selectPlan(for: claudeAccount, audioByteCount: 80_000, audioDurationSeconds: 2.5)
        #expect(!claudePlan.usesNativeAudio)
        #expect(claudePlan.wireProtocol == .anthropicMessages)
        #expect(claudePlan.modelIdentifier == "claude-haiku-4-5")

        let chatGPTAccount = makeSampleAccount(
            provider: .chatGPT,
            models: [
                makeSampleModel("gpt-5.4"),
                makeSampleModel("gpt-5.4-mini"),
            ],
        )
        let chatGPTPlan = KeyboardModelRouter.selectPlan(for: chatGPTAccount, audioByteCount: 80_000, audioDurationSeconds: 2.5)
        #expect(!chatGPTPlan.usesNativeAudio)
        #expect(chatGPTPlan.wireProtocol == .openAIResponses)
        #expect(chatGPTPlan.modelIdentifier == "gpt-5.4-mini")
        #expect(chatGPTPlan.lowReasoningEffort)

        let kimiAccount = makeSampleAccount(
            provider: .kimiCode,
            models: [
                makeSampleModel("kimi-for-coding"),
                makeSampleModel("k3.2-flash"),
            ],
        )
        let kimiPlan = KeyboardModelRouter.selectPlan(for: kimiAccount, audioByteCount: 80_000, audioDurationSeconds: 2.5, hasKWWKCredentials: true)
        #expect(!kimiPlan.usesNativeAudio)
        #expect(kimiPlan.wireProtocol == .anthropicMessages)
        #expect(kimiPlan.modelIdentifier == "k3.2-flash")
    }

    // MARK: - 4. Polish Service Error Preservation & 401 Refresh Retry

    @Test
    func `polish service preserves raw text on timeout, offline, and quota errors, and retries once after 401 OAuth refresh`() async throws {
        let store = KeyboardMemoryCredentialStore()
        let claudeAccount = makeSampleAccount(id: "claude-acct", provider: .claude)
        try store.save(makeSampleStoredCredential(provider: "anthropic", access: "stale-token", refresh: "valid-refresh"), for: "claude-acct")

        // 1. Timeout preserves raw text cleanly.
        let slowService = KeyboardPolishService(
            credentialManager: KeyboardCredentialManager(store: store, lockDirectory: nil),
            timeoutSeconds: 0.05,
            httpExecutor: { _ in
                try await Task.sleep(for: .milliseconds(500))
                let resp = HTTPURLResponse(url: URL(string: "https://api.anthropic.com")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
        )
        let timedOut = await slowService.polish(rawTranscript: "keep my words", wavAudioData: nil, audioDurationSeconds: 1, account: claudeAccount)
        #expect(timedOut == .fallbackToRaw(text: "keep my words", reason: .timedOut))

        // 2. Offline preserves raw text cleanly.
        let offlineService = KeyboardPolishService(
            credentialManager: KeyboardCredentialManager(store: store, lockDirectory: nil),
            httpExecutor: { _ in throw URLError(.notConnectedToInternet) },
        )
        let offline = await offlineService.polish(rawTranscript: "offline draft", wavAudioData: nil, audioDurationSeconds: 1, account: claudeAccount)
        #expect(offline == .fallbackToRaw(text: "offline draft", reason: .offline))

        // 3. Quota / 429 preserves raw text cleanly.
        let quotaService = KeyboardPolishService(
            credentialManager: KeyboardCredentialManager(store: store, lockDirectory: nil),
            httpExecutor: { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
        )
        let quota = await quotaService.polish(rawTranscript: "quota draft", wavAudioData: nil, audioDurationSeconds: 1, account: claudeAccount)
        #expect(quota == .fallbackToRaw(text: "quota draft", reason: .quotaOrRateLimited))

        // 4. 401 triggers single OAuth refresh and retries polish to success.
        let refreshCalls = OSAllocatedUnfairLock(initialState: 0)
        let credManager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                refreshCalls.withLock { $0 += 1 }
                let json = """
                {"access_token":"fresh-token","refresh_token":"fresh-refresh","expires_in":3600}
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )
        let polishAttempts = OSAllocatedUnfairLock(initialState: 0)
        let retryService = KeyboardPolishService(
            credentialManager: credManager,
            httpExecutor: { request in
                let attempt = polishAttempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer stale-token")
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token")
                let body = """
                {"content":[{"type":"text","text":"Clean polished sentence."}]}
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), resp)
            },
        )

        let retried = await retryService.polish(rawTranscript: "um clean polished sentence", wavAudioData: nil, audioDurationSeconds: 2, account: claudeAccount)
        #expect(retried == .polished("Clean polished sentence."))
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(polishAttempts.withLock { $0 } == 2)
        #expect(try store.credential(for: "claude-acct")?.tokens?.access == "fresh-token")
    }

    // MARK: - 5. "Use Original Now", "Revert to Original", and Guideline 4.4.1 Editing Keys

    @Test
    @MainActor
    func `Use Original Now inserts raw text immediately and Revert toggles polished vs raw safely via textDocumentProxy`() {
        let proxy = MockKeyboardTextProxy()
        let sm = KeyboardStateMachine()

        // Escape hatch: "Use Original Now" during polishing inserts raw text immediately.
        sm.beginRecording()
        sm.updateLiveTranscript(stable: "hello um world", volatile: "")
        sm.enterPolishing(rawDraft: "hello um world")
        #expect(sm.snapshot.visualState == .polishing)

        sm.useRawImmediately(using: proxy)
        #expect(proxy.buffer == "hello um world")
        #expect(sm.snapshot.visualState == .ready)

        // Polished insertion enters .done, allowing reversible Revert / Restore Polished.
        proxy.buffer = "Prefix: "
        sm.enterPolishing(rawDraft: "um meet at 3")
        sm.finishWithPolishedResult(
            rawText: "um meet at 3",
            outcome: .polished("Meet at 3."),
            subscriptionName: "Claude",
            using: proxy,
        )
        #expect(proxy.buffer == "Prefix: Meet at 3.")
        #expect(sm.snapshot.visualState == .done)
        #expect(sm.snapshot.lastInsertion?.isShowingRaw == false)

        // Revert replaces ONLY the inserted polished text with the raw text.
        #expect(sm.toggleRevertLastInsertion(using: proxy))
        #expect(proxy.buffer == "Prefix: um meet at 3")
        #expect(sm.snapshot.lastInsertion?.isShowingRaw == true)

        // Tapping again restores the polished text.
        #expect(sm.toggleRevertLastInsertion(using: proxy))
        #expect(proxy.buffer == "Prefix: Meet at 3.")
        #expect(sm.snapshot.lastInsertion?.isShowingRaw == false)

        // If user moved cursor / appended unrelated text, revert refuses to corrupt unrelated text.
        proxy.insertText(" extra")
        #expect(!sm.toggleRevertLastInsertion(using: proxy))
        #expect(proxy.buffer == "Prefix: Meet at 3. extra")
        #expect(sm.snapshot.visualState == .ready)
    }

    @Test
    @MainActor
    func `Guideline 4.4.1 bottom editing bar keys respond in noaccess and fallback states and are disabled during recording and polishing`() {
        let proxy = MockKeyboardTextProxy()
        let sm = KeyboardStateMachine()

        for interactiveState in [KeyboardVisualState.noaccess, .fallback, .ready, .recover] {
            proxy.buffer = ""
            switch interactiveState {
            case .noaccess:
                sm.configureEnvironment(hasFullAccess: false, options: [.systemVoice], selectedOption: .systemVoice, pendingRecovery: nil, needsInputModeSwitchKey: true)
            case .fallback:
                sm.configureEnvironment(hasFullAccess: true, options: [.systemVoice], selectedOption: .systemVoice, pendingRecovery: nil, needsInputModeSwitchKey: false)
                sm.enterFallback(reason: .lockdownOrUnavailable)
            case .ready:
                sm.configureEnvironment(hasFullAccess: true, options: [.systemVoice], selectedOption: .systemVoice, pendingRecovery: nil, needsInputModeSwitchKey: false, clearFallback: true)
            case .recover:
                sm.configureEnvironment(
                    hasFullAccess: true,
                    options: [.systemVoice],
                    selectedOption: .systemVoice,
                    pendingRecovery: KeyboardRecoveryDraft(text: "draft", createdAt: .now, source: .interruptedRecording, wavFileName: nil),
                    needsInputModeSwitchKey: false,
                )
            default:
                break
            }

            #expect(sm.snapshot.visualState == interactiveState)
            #expect(sm.handleInsertKey(",", using: proxy))
            #expect(sm.handleInsertKey(".", using: proxy))
            #expect(sm.handleInsertKey(" ", using: proxy))
            #expect(sm.handleReturnKey(using: proxy))
            #expect(proxy.buffer == ",. \n")
            #expect(sm.handleBackspaceKey(using: proxy))
            #expect(proxy.buffer == ",. ")
        }

        // Disabled during recording and polishing so stray taps cannot corrupt active dictation.
        sm.configureEnvironment(hasFullAccess: true, options: [.systemVoice], selectedOption: .systemVoice, pendingRecovery: nil, needsInputModeSwitchKey: false)
        sm.beginRecording()
        proxy.buffer = "keep"
        #expect(!sm.handleInsertKey(" ", using: proxy))
        #expect(!sm.handleBackspaceKey(using: proxy))
        #expect(!sm.handleReturnKey(using: proxy))
        #expect(proxy.buffer == "keep")

        sm.enterPolishing(rawDraft: "draft")
        #expect(!sm.handleInsertKey(".", using: proxy))
        #expect(!sm.handleBackspaceKey(using: proxy))
        #expect(!sm.handleReturnKey(using: proxy))
        #expect(proxy.buffer == "keep")
    }

    @Test
    @MainActor
    func `DataMaintenance reset clears keyboard App Group artifacts and keyboard preferences`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-kb-reset-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let lib = root.appendingPathComponent("Library", isDirectory: true)
        let tmp = root.appendingPathComponent("tmp", isDirectory: true)
        let db = root.appendingPathComponent("db", isDirectory: true)
        let cloudDir = root.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
        let subDir = root.appendingPathComponent("AppGroup/Models/Subscriptions", isDirectory: true)
        let lockDir = root.appendingPathComponent("AppGroup/Locks", isDirectory: true)
        let kbDir = root.appendingPathComponent("AppGroup/Keyboard", isDirectory: true)
        for dir in [docs, lib, tmp, db, cloudDir, subDir, lockDir, kbDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let wav = kbDir.appendingPathComponent("recovery.wav")
        let txt = kbDir.appendingPathComponent("recovery.txt")
        try Data("wav".utf8).write(to: wav)
        try Data("txt".utf8).write(to: txt)

        let stdSuite = "fd-kb-reset-std-\(UUID().uuidString)"
        let kbSuite = "fd-kb-reset-grp-\(UUID().uuidString)"
        let stdDefaults = UserDefaults(suiteName: stdSuite)!
        let kbDefaults = UserDefaults(suiteName: kbSuite)!
        defer {
            stdDefaults.removePersistentDomain(forName: stdSuite)
            kbDefaults.removePersistentDomain(forName: kbSuite)
        }

        KeyboardPreferences.setSelectedAccountID("acct-claude", in: kbDefaults, notify: false)
        KeyboardPreferences.setCloudDisclosureAccepted(true, in: kbDefaults)
        KeyboardPreferences.recordExtensionObservation(hasFullAccess: true, in: kbDefaults, notify: false)

        DataMaintenance.resetHooksForTesting()
        defer { DataMaintenance.resetHooksForTesting() }

        let terminated = OSAllocatedUnfairLock(initialState: false)
        DataMaintenance.appGroupCloudModelsURL = { cloudDir }
        DataMaintenance.appGroupSubscriptionAccountsURL = { subDir }
        DataMaintenance.appGroupSubscriptionLocksURL = { lockDir }
        DataMaintenance.appGroupKeyboardURL = { kbDir }
        DataMaintenance.appGroupKeyboardDefaults = { kbDefaults }
        DataMaintenance.terminationHandler = { terminated.withLock { $0 = true } }
        DataMaintenance.resetTargetsProvider = {
            .init(
                documents: [docs],
                library: [lib],
                temporary: tmp,
                databaseDir: db,
                defaults: stdDefaults,
                domain: stdSuite,
                cleanCaches: {},
                legacyDatabaseReset: {},
            )
        }

        await DataMaintenance.reset()

        #expect(terminated.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        #expect(!FileManager.default.fileExists(atPath: txt.path))
        #expect(KeyboardPreferences.selectedAccountID(in: kbDefaults) == nil)
        #expect(!KeyboardPreferences.hasAcceptedCloudDisclosure(in: kbDefaults))
        #expect(!KeyboardPreferences.lastKnownHasFullAccess(in: kbDefaults))
    }

    // MARK: - 6. Real InputViewController Mounting, Weak Proxy Safety & View Regressions

    #if !targetEnvironment(macCatalyst)
        @Test
        @MainActor
        func `FlowDownKeyboardInputViewController enables UIInputView self-sizing and locks height to 272 pt on mount`() {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
            let hostVC = UIViewController()
            hostVC.traitOverrides.verticalSizeClass = .regular
            window.rootViewController = hostVC
            hostVC.loadViewIfNeeded()
            hostVC.view.frame = window.bounds

            let vc = FlowDownKeyboardInputViewController()
            vc.traitOverrides.verticalSizeClass = .regular
            hostVC.addChild(vc)
            vc.loadViewIfNeeded()
            vc.view.translatesAutoresizingMaskIntoConstraints = false
            hostVC.view.addSubview(vc.view)
            NSLayoutConstraint.activate([
                vc.view.leadingAnchor.constraint(equalTo: hostVC.view.leadingAnchor),
                vc.view.trailingAnchor.constraint(equalTo: hostVC.view.trailingAnchor),
                vc.view.bottomAnchor.constraint(equalTo: hostVC.view.bottomAnchor),
            ])
            vc.didMove(toParent: hostVC)
            vc.beginAppearanceTransition(true, animated: false)
            hostVC.view.setNeedsLayout()
            hostVC.view.layoutIfNeeded()
            vc.endAppearanceTransition()

            #expect(vc.inputView?.allowsSelfSizing == true)
            #expect((vc.view as? UIInputView)?.allowsSelfSizing == true)
            #expect(vc.keyboardView.bounds.height == KeyboardLayoutMetrics.portraitTotalHeight)
            let fitted = vc.view.systemLayoutSizeFitting(
                CGSize(width: 393, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel,
            )
            #expect(fitted.height == KeyboardLayoutMetrics.portraitTotalHeight)

            vc.beginAppearanceTransition(false, animated: false)
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()
            vc.endAppearanceTransition()
            window.rootViewController = nil
        }
    #endif

    @Test
    @MainActor
    func `UITextDocumentProxyAdapter safely no-ops when underlying proxy is nil`() {
        let adapter = UITextDocumentProxyAdapter { nil }
        adapter.insertText("ignored")
        adapter.deleteBackward()

        #expect(adapter.hasText == false)
        #expect(adapter.documentContextBeforeInput == nil)
        #expect(adapter.selectedText == nil)
        #expect(adapter.returnKeyType == .default)

        let sm = KeyboardStateMachine()
        #expect(sm.handleInsertKey(" ", using: adapter))
        #expect(sm.handleBackspaceKey(using: adapter))
        #expect(sm.handleReturnKey(using: adapter))
    }

    @Test
    @MainActor
    func `drawer is opaque, hides underlying layers, avoids 33 Hz rebuilds during recording, locks height during inline cloud disclosure, and disables pill in noaccess`() {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        let keyboardView = FlowDownKeyboardView(isCompactHeight: false)
        keyboardView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(keyboardView)
        NSLayoutConstraint.activate([
            keyboardView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            keyboardView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            keyboardView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])

        let claudeAccount = makeSampleAccount(id: "c-drawer", provider: .claude)
        let options: [KeyboardSubscriptionOption] = [.systemVoice, .subscription(claudeAccount)]

        func measureHeight() -> (bounds: CGFloat, fitted: CGFloat) {
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let fitted = keyboardView.systemLayoutSizeFitting(
                CGSize(width: 393, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel,
            )
            return (keyboardView.bounds.height, fitted.height)
        }

        // 1. Opaque drawer hides underlying top/center/bottom containers and keeps 0 pt variance.
        keyboardView.apply(snapshot: KeyboardViewSnapshot(
            visualState: .ready,
            selectedOption: .systemVoice,
            availableOptions: options,
            isSubscriptionDrawerOpen: true,
        ))
        let drawerPortrait = measureHeight()
        #expect(drawerPortrait.bounds == 272)
        #expect(drawerPortrait.fitted == 272)
        #expect(!keyboardView.testDrawerOverlay.isHidden)
        #expect(keyboardView.testDrawerOverlay.isOpaque)
        #expect(keyboardView.testDrawerOverlay.alpha == 1)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let resolved = keyboardView.testDrawerOverlay.backgroundColor?.resolvedColor(
                with: UITraitCollection(userInterfaceStyle: style),
            )
            var alpha: CGFloat = 0
            resolved?.getRed(nil, green: nil, blue: nil, alpha: &alpha)
            #expect(alpha == 1.0)
        }
        #expect(isEffectivelyHidden(keyboardView.testSubscriptionPill, inside: keyboardView))
        #expect(isEffectivelyHidden(keyboardView.testNoticeCTAButton, inside: keyboardView))
        #expect(isEffectivelyHidden(keyboardView.testSpaceButton, inside: keyboardView))

        // 2. Inline 5.1.2(i) first-cloud disclosure locks strictly to 272 pt portrait & 216 pt compact including AX XXXL.
        let disclosureSnapshot = KeyboardViewSnapshot(
            visualState: .ready,
            selectedOption: .systemVoice,
            availableOptions: options,
            isSubscriptionDrawerOpen: true,
            pendingCloudDisclosureAccount: claudeAccount,
        )
        keyboardView.apply(snapshot: disclosureSnapshot)
        #expect(!keyboardView.testDrawerConsentContainer.isHidden)
        let discPortrait = measureHeight()
        #expect(discPortrait.bounds == 272)
        #expect(discPortrait.fitted == 272)

        keyboardView.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        keyboardView.apply(snapshot: disclosureSnapshot)
        let discPortraitAX = measureHeight()
        #expect(discPortraitAX.bounds == 272)
        #expect(discPortraitAX.fitted == 272)

        keyboardView.updateCompactHeight(true)
        keyboardView.apply(snapshot: disclosureSnapshot)
        let discCompactAX = measureHeight()
        #expect(discCompactAX.bounds == 216)
        #expect(discCompactAX.fitted == 216)

        keyboardView.traitOverrides.preferredContentSizeCategory = .large
        keyboardView.apply(snapshot: disclosureSnapshot)
        let discCompact = measureHeight()
        #expect(discCompact.bounds == 216)
        #expect(discCompact.fitted == 216)
        keyboardView.updateCompactHeight(false)

        // 3. 50 rapid audioLevel updates during recording trigger 0 drawer rebuilds.
        let rebuildsBeforeRecording = keyboardView.testDrawerRebuildCount
        for tick in 0 ..< 50 {
            keyboardView.apply(snapshot: KeyboardViewSnapshot(
                visualState: .recording,
                selectedOption: .subscription(claudeAccount),
                availableOptions: options,
                stableTranscript: "Speaking live",
                volatileTranscript: " tick \(tick)",
                recordingSeconds: tick / 10,
                audioLevel: Float(tick % 10) / 10.0,
            ))
        }
        #expect(keyboardView.testDrawerRebuildCount == rebuildsBeforeRecording)

        // 4. .noaccess disables subscription pill and hides chevron (and blocks drawer), while keeping title readable.
        keyboardView.apply(snapshot: KeyboardViewSnapshot(
            visualState: .noaccess,
            selectedOption: .systemVoice,
            availableOptions: options,
            isSubscriptionDrawerOpen: true,
        ))
        _ = measureHeight()
        #expect(keyboardView.testSubscriptionChevron.isHidden)
        #expect(!keyboardView.testSubscriptionPill.isUserInteractionEnabled)
        #expect(keyboardView.testDrawerOverlay.isHidden)
        #expect(keyboardView.testSubscriptionTitleLabel.bounds.width > 40)
        #expect(keyboardView.testSubscriptionPill.bounds.width > 60)

        // 5. Long subscription names stay readable and never overlap top-right controls across ready & polishing.
        let longAccount = makeSampleAccount(
            id: "c-long",
            provider: .claude,
            displayName: "Claude (very-long-enterprise-account@subdomain.example.com #abcd)",
        )
        keyboardView.apply(snapshot: KeyboardViewSnapshot(
            visualState: .polishing,
            selectedOption: .subscription(longAccount),
            availableOptions: [.systemVoice, .subscription(longAccount)],
            stableTranscript: "Draft text",
        ))
        _ = measureHeight()
        #expect(keyboardView.testSubscriptionTitleLabel.bounds.width > 80)
        let pillInView = keyboardView.testSubscriptionPill.convert(keyboardView.testSubscriptionPill.bounds, to: keyboardView)
        let actionInView = keyboardView.testTopActionPill.convert(keyboardView.testTopActionPill.bounds, to: keyboardView)
        #expect(pillInView.maxX <= actionInView.minX - 7.5)

        keyboardView.apply(snapshot: KeyboardViewSnapshot(
            visualState: .ready,
            selectedOption: .subscription(longAccount),
            availableOptions: [.systemVoice, .subscription(longAccount)],
        ))
        _ = measureHeight()
        #expect(!keyboardView.testSubscriptionChevron.isHidden)
        #expect(keyboardView.testSubscriptionPill.isUserInteractionEnabled)
        #expect(keyboardView.testSubscriptionTitleLabel.bounds.width > 80)
        let pillReadyInView = keyboardView.testSubscriptionPill.convert(keyboardView.testSubscriptionPill.bounds, to: keyboardView)
        let settingsInView = keyboardView.testSettingsButton.convert(keyboardView.testSettingsButton.bounds, to: keyboardView)
        #expect(pillReadyInView.maxX <= settingsInView.minX - 7.5)
    }

    // MARK: - 7. Keychain Store, Cross-Process Lock, CAS Anti-Resurrection & Refresh Safety

    @Test
    func `KeyboardKeychainCredentialStore validates AppIdentifierPrefix and surfaces deviceLocked without mutating storage`() throws {
        for invalid in [nil, "", "   ", "$(AppIdentifierPrefix)", "$(AppIdentifierPrefix).", "964G86XT2P"] {
            #expect(KeyboardKeychainCredentialStore.resolvedSharedAccessGroup(rawPrefix: invalid) == nil)
        }

        let resolved = KeyboardKeychainCredentialStore.resolvedSharedAccessGroup(rawPrefix: "964G86XT2P.")
        let resolvedTrimmed = KeyboardKeychainCredentialStore.resolvedSharedAccessGroup(rawPrefix: " 964G86XT2P. ")
        #if targetEnvironment(macCatalyst)
            #expect(resolved == nil)
            #expect(resolvedTrimmed == nil)
        #else
            #expect(resolved == "964G86XT2P.wiki.qaq.flow.subscription")
            #expect(resolvedTrimmed == "964G86XT2P.wiki.qaq.flow.subscription")
        #endif

        let mockOps = MockKeyboardKeychainOperations()
        let store = KeyboardKeychainCredentialStore(
            service: KeyboardKeychainCredentialStore.serviceName,
            accessGroup: "964G86XT2P.wiki.qaq.flow.subscription",
            keychain: mockOps,
        )
        let seeded = makeSampleStoredCredential(provider: "anthropic", access: "acc-locked", refresh: "ref-locked")
        mockOps.seed(
            service: KeyboardKeychainCredentialStore.serviceName,
            accessGroup: "964G86XT2P.wiki.qaq.flow.subscription",
            account: "acct-locked/credential",
            data: try JSONEncoder().encode(seeded),
        )

        mockOps.setCopyMatchingErrorStatus(errSecInteractionNotAllowed)
        #expect(throws: KeyboardCredentialError.deviceLocked) {
            _ = try store.credential(for: "Acct-Locked")
        }
        #expect(mockOps.addCount == 0)
        #expect(mockOps.updateCount == 0)

        // Unlocking returns the untouched credential intact.
        mockOps.setCopyMatchingErrorStatus(nil)
        #expect(try store.credential(for: "Acct-Locked") == seeded)
    }

    @Test
    func `SubscriptionCredential and KeyboardStoredCredential round-trip all fields including earliestRefreshAt and extras`() throws {
        let expiresAt = Date(timeIntervalSince1970: 1_800_003_600)
        let earliestRefreshAt = Date(timeIntervalSince1970: 1_800_000_500)
        let savedAt = Date(timeIntervalSince1970: 1_799_999_000)

        let kwwk = OAuthCredentials(
            access: "full-access-token",
            refresh: "full-refresh-token",
            expires: Int64(expiresAt.timeIntervalSince1970 * 1000),
            extras: [
                "nullVal": .null,
                "boolVal": .bool(true),
                "intVal": .int(42),
                "doubleVal": .double(3.5),
                "endpoint": .string("https://api.individual.githubcopilot.com"),
                "list": .array([.string("a"), .int(1)]),
                "nested": .object(["count": .int(3), "ok": .bool(false)]),
            ],
        )
        let original = SubscriptionCredential(
            tokens: SubscriptionCredential.Tokens(
                access: "full-access-token",
                refresh: "full-refresh-token",
                expiresAt: expiresAt,
                earliestRefreshAt: earliestRefreshAt,
                scopes: ["openid", "profile", "offline_access"],
            ),
            idToken: "id-token-payload",
            clientID: "client-full-id",
            subject: "subject-full-id",
            savedAt: savedAt,
            provider: "google-ai-ultra",
            kwwkCredentials: kwwk,
            kwwkStoreID: "google-ai-ultra",
        )

        let encodedFromMain = try JSONEncoder().encode(original)
        let decodedInKeyboard = try JSONDecoder().decode(KeyboardStoredCredential.self, from: encodedFromMain)

        #expect(decodedInKeyboard.tokens?.access == "full-access-token")
        #expect(decodedInKeyboard.tokens?.refresh == "full-refresh-token")
        #expect(decodedInKeyboard.tokens?.expiresAt == expiresAt)
        #expect(decodedInKeyboard.tokens?.earliestRefreshAt == earliestRefreshAt)
        #expect(decodedInKeyboard.tokens?.scopes == ["openid", "profile", "offline_access"])
        #expect(decodedInKeyboard.idToken == "id-token-payload")
        #expect(decodedInKeyboard.clientID == "client-full-id")
        #expect(decodedInKeyboard.subject == "subject-full-id")
        #expect(decodedInKeyboard.savedAt == savedAt)
        #expect(decodedInKeyboard.provider == "google-ai-ultra")
        #expect(decodedInKeyboard.kwwkStoreID == "google-ai-ultra")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["nullVal"] == .null)
        #expect(decodedInKeyboard.kwwkCredentials?.extras["boolVal"] == .bool(true))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["intVal"] == .int(42))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["doubleVal"] == .double(3.5))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["endpoint"] == .string("https://api.individual.githubcopilot.com"))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["list"] == .array([.string("a"), .int(1)]))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["nested"] == .object(["count": .int(3), "ok": .bool(false)]))

        let reencodedFromKeyboard = try JSONEncoder().encode(decodedInKeyboard)
        let decodedBackInMain = try JSONDecoder().decode(SubscriptionCredential.self, from: reencodedFromKeyboard)
        #expect(decodedBackInMain == original)
    }

    @Test
    func `KeyboardCrossProcessLock matches SubscriptionCrossProcessLock filename and enforces mutual exclusion across concurrent tasks`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-lock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for accountID in ["ACCT-123", "User/Email@Example.com:42", "a_b-c", "UPPER CASE!@#"] {
            let kbURL = KeyboardCrossProcessLock.lockFileURL(for: accountID, in: dir)
            let appURL = SubscriptionCrossProcessLock.lockFileURL(for: accountID, in: dir)
            #expect(kbURL == appURL)
            #expect(kbURL.lastPathComponent.hasPrefix("subscription-"))
            #expect(kbURL.lastPathComponent.hasSuffix(".lock"))
        }
        #expect(
            KeyboardCrossProcessLock.lockFileURL(for: "User/Email@Example.com:42", in: dir).lastPathComponent
                == "subscription-user_email_example_com_42.lock",
        )

        struct Metrics: Sendable {
            var active = 0
            var maxActive = 0
            var completed = 0
        }
        let metrics = OSAllocatedUnfairLock(initialState: Metrics())
        let firstEntered = AsyncLatch()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await SubscriptionCrossProcessLock.withAccountLock(
                    accountID: "shared-race",
                    directory: dir,
                    timeout: .seconds(5),
                ) {
                    metrics.withLock { m in
                        m.active += 1
                        m.maxActive = max(m.maxActive, m.active)
                    }
                    firstEntered.signal()
                    try await Task.sleep(for: .milliseconds(60))
                    metrics.withLock { m in
                        m.active -= 1
                        m.completed += 1
                    }
                }
            }
            for _ in 0 ..< 2 {
                group.addTask {
                    await firstEntered.wait()
                    try await KeyboardCrossProcessLock.withAccountLock(
                        accountID: "shared-race",
                        directory: dir,
                        timeout: .seconds(5),
                    ) {
                        metrics.withLock { m in
                            m.active += 1
                            m.maxActive = max(m.maxActive, m.active)
                        }
                        try await Task.sleep(for: .milliseconds(30))
                        metrics.withLock { m in
                            m.active -= 1
                            m.completed += 1
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        let result = metrics.withLock { $0 }
        #expect(result.completed == 3)
        #expect(result.active == 0)
        #expect(result.maxActive == 1)
    }

    @Test
    func `CAS anti-resurrection prevents signed-out deletion resurrection and prevents stale refresh or terminal error from overwriting newer login`() async throws {
        // Case 1: Credential deleted while OAuth refresh is in flight -> must NOT resurrect deleted entry.
        do {
            let store = KeyboardMemoryCredentialStore()
            let expired = makeSampleStoredCredential(
                provider: "anthropic",
                access: "old-access",
                refresh: "refresh-old",
                expiresAt: Date.now.addingTimeInterval(-60),
            )
            try store.save(expired, for: "acct-cas-del")

            let refreshEntered = AsyncLatch()
            let allowReturn = AsyncLatch()
            let persisted = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    refreshEntered.signal()
                    await allowReturn.wait()
                    let json = #"{"access_token":"ghost-access","refresh_token":"ghost-refresh","expires_in":3600}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(json.utf8), resp)
                },
                onStatePersisted: { persisted.withLock { $0 += 1 } },
            )

            let refreshTask = Task {
                try await manager.validCredential(for: "acct-cas-del", provider: .claude)
            }
            await refreshEntered.wait()
            store.removeCredential(for: "acct-cas-del")
            allowReturn.signal()

            await #expect(throws: KeyboardCredentialError.signInRequired) {
                _ = try await refreshTask.value
            }
            #expect(try store.credential(for: "acct-cas-del") == nil)
            #expect(persisted.withLock { $0 } == 0)
        }

        // Case 2: Credential replaced by newer login while stale refresh succeeds -> must NOT overwrite newer login.
        do {
            let store = KeyboardMemoryCredentialStore()
            let expired = makeSampleStoredCredential(
                provider: "anthropic",
                access: "old-access",
                refresh: "refresh-old",
                expiresAt: Date.now.addingTimeInterval(-60),
            )
            let newer = makeSampleStoredCredential(
                provider: "anthropic",
                access: "access-new",
                refresh: "refresh-new",
                expiresAt: Date.now.addingTimeInterval(7200),
            )
            try store.save(expired, for: "acct-cas-swap")

            let refreshEntered = AsyncLatch()
            let allowReturn = AsyncLatch()
            let persisted = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    refreshEntered.signal()
                    await allowReturn.wait()
                    let json = #"{"access_token":"stale-rotated","refresh_token":"stale-refresh","expires_in":3600}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(json.utf8), resp)
                },
                onStatePersisted: { persisted.withLock { $0 += 1 } },
            )

            let refreshTask = Task {
                try await manager.validCredential(for: "acct-cas-swap", provider: .claude)
            }
            await refreshEntered.wait()
            try store.save(newer, for: "acct-cas-swap")
            allowReturn.signal()

            let resolved = try await refreshTask.value
            #expect(resolved.tokens?.access == "access-new")
            #expect(resolved.tokens?.refresh == "refresh-new")
            #expect(try store.credential(for: "acct-cas-swap")?.tokens?.access == "access-new")
            #expect(try store.credential(for: "acct-cas-swap")?.tokens?.refresh == "refresh-new")
            #expect(persisted.withLock { $0 } == 0)
        }

        // Case 3: Credential replaced by newer login while stale refresh hits terminal invalid_grant -> must NOT wipe newer login.
        do {
            let store = KeyboardMemoryCredentialStore()
            let expired = makeSampleStoredCredential(
                provider: "anthropic",
                access: "old-access",
                refresh: "refresh-old",
                expiresAt: Date.now.addingTimeInterval(-60),
            )
            let newer = makeSampleStoredCredential(
                provider: "anthropic",
                access: "access-new",
                refresh: "refresh-new",
                expiresAt: Date.now.addingTimeInterval(7200),
            )
            try store.save(expired, for: "acct-cas-err")

            let refreshEntered = AsyncLatch()
            let allowReturn = AsyncLatch()
            let persisted = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    refreshEntered.signal()
                    await allowReturn.wait()
                    let json = #"{"error":"invalid_grant"}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                    return (Data(json.utf8), resp)
                },
                onStatePersisted: { persisted.withLock { $0 += 1 } },
            )

            let refreshTask = Task {
                try await manager.validCredential(for: "acct-cas-err", provider: .claude)
            }
            await refreshEntered.wait()
            try store.save(newer, for: "acct-cas-err")
            allowReturn.signal()

            let resolved = try await refreshTask.value
            #expect(resolved.tokens?.access == "access-new")
            #expect(resolved.tokens?.refresh == "refresh-new")
            #expect(try store.credential(for: "acct-cas-err")?.tokens?.refresh == "refresh-new")
            #expect(persisted.withLock { $0 } == 0)
        }
    }

    @Test
    func `Google AI Ultra missing local config returns temporarilyUnavailable and never wipes Keychain or DPoP private key`() async throws {
        let privKey = P256.Signing.PrivateKey()
        let pubRaw = privKey.publicKey.rawRepresentation
        let dpopJWK: KeyboardJSONValue = .object([
            "kty": .string("EC"),
            "crv": .string("P-256"),
            "x": .string(KeyboardCredentialManager.base64URLEncode(pubRaw.prefix(32))),
            "y": .string(KeyboardCredentialManager.base64URLEncode(pubRaw.suffix(32))),
            "d": .string(KeyboardCredentialManager.base64URLEncode(privKey.rawRepresentation)),
        ])

        let missingCases: [(String, [String: KeyboardJSONValue])] = [
            ("missing-dpop", ["clientId": .string("cid"), "clientSecret": .string("csec")]),
            ("missing-client-id", ["dpopKey": dpopJWK, "clientSecret": .string("csec")]),
            ("missing-client-secret", ["dpopKey": dpopJWK, "clientId": .string("cid")]),
        ]

        for (caseID, extras) in missingCases {
            let store = KeyboardMemoryCredentialStore()
            let original = makeSampleStoredCredential(
                provider: "google-ai-ultra",
                access: "expired-google-access",
                refresh: "google-refresh",
                expiresAt: Date.now.addingTimeInterval(-120),
                kwwkExtras: extras,
            )
            try store.save(original, for: caseID)

            let httpCalls = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    httpCalls.withLock { $0 += 1 }
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                onStatePersisted: {},
            )

            await #expect(throws: KeyboardCredentialError.temporarilyUnavailable) {
                _ = try await manager.validCredential(for: caseID, provider: .googleAIUltra)
            }
            #expect(httpCalls.withLock { $0 } == 0)
            let retained = try #require(try store.credential(for: caseID))
            #expect(retained == original)
            if extras["dpopKey"] != nil {
                #expect(retained.kwwkCredentials?.extras["dpopKey"] == dpopJWK)
            }
        }
    }

    @Test
    func `OAuth2 token refresh error classification distinguishes bare 401 and 403 from explicit terminal invalid_grant`() async throws {
        // Bare 401 and 403 -> .temporarilyUnavailable (never .signInExpired)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 401, data: Data()) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 401, data: Data(#"{"message":"Unauthorized"}"#.utf8)) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 403, data: Data()) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 403, data: Data(#"{"error":"invalid_grant"}"#.utf8)) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 429, data: Data(#"{"error":"invalid_grant"}"#.utf8)) == .temporarilyUnavailable)

        // Explicit terminal error code -> .signInExpired
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 400, data: Data(#"{"error":"invalid_grant"}"#.utf8)) == .signInExpired)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 401, data: Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8)) == .signInExpired)

        // End-to-end: bare 401 on /token never wipes Keychain.
        let store = KeyboardMemoryCredentialStore()
        let original = makeSampleStoredCredential(
            provider: "anthropic",
            access: "expired-acc",
            refresh: "keep-ref",
            expiresAt: Date.now.addingTimeInterval(-60),
        )
        try store.save(original, for: "acct-bare-401")
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
            onStatePersisted: {},
        )
        await #expect(throws: KeyboardCredentialError.temporarilyUnavailable) {
            _ = try await manager.validCredential(for: "acct-bare-401", provider: .claude)
        }
        #expect(try store.credential(for: "acct-bare-401") == original)
    }

    @Test
    func `OAuth refresh preserves existing refresh_token when server returns empty string and parseExpiresInSeconds handles numeric types cleanly`() async throws {
        // parseExpiresInSeconds handles Int, Int64, Double, numeric String, and ignores Booleans.
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(Int(1800), default: 60) == 1800)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(Int64(3600), default: 60) == 3600)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(Double(900.5), default: 60) == 900.5)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds("4200", default: 60) == 4200)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(" 1234.5 ", default: 60) == 1234.5)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(NSNumber(value: true), default: 60) == 60)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(NSNumber(value: false), default: 60) == 60)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(0, default: 60) == 60)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds("not-a-number", default: 60) == 60)

        let store = KeyboardMemoryCredentialStore()
        let original = makeSampleStoredCredential(
            provider: "anthropic",
            access: "expired-acc",
            refresh: "preserved-refresh-token",
            expiresAt: Date.now.addingTimeInterval(-60),
        )
        try store.save(original, for: "acct-empty-rt")

        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                let json = #"{"access_token":"rotated-acc","refresh_token":"","expires_in":"7200"}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )

        let renewed = try await manager.validCredential(for: "acct-empty-rt", provider: .claude)
        #expect(renewed.tokens?.access == "rotated-acc")
        #expect(renewed.tokens?.refresh == "preserved-refresh-token")
        #expect(renewed.kwwkCredentials?.refresh == "preserved-refresh-token")
    }

    // MARK: - 8. Full 14-Provider Wire Matrix, HTTP 403 Safety & Unified 9s Deadline

    @Test
    func `all 14 providers build valid requests, endpoints, headers, and parse responses including Trae, ChatGPT reasoning guard, Kimi adaptive thinking, Google SSE, Copilot token header, WorkBuddy region parity, Claude URL, and OpenRouter 200 error`() async throws {
        // 1. Matrix check across all 14 providers.
        #expect(KeyboardSubscriptionProvider.allCases.count == 14)

        for provider in KeyboardSubscriptionProvider.allCases {
            let account = makeSampleAccount(id: "mat-\(provider.rawValue)", provider: provider)
            let cred = makeSampleStoredCredential(provider: provider.rawValue, access: "tok-\(provider.rawValue)")
            let plan = KeyboardModelRouter.selectPlan(
                for: account,
                audioByteCount: 0,
                audioDurationSeconds: 0,
                hasKWWKCredentials: true,
            )
            let req = try KeyboardPolishService.buildRequest(
                plan: plan,
                account: account,
                credential: cred,
                token: "tok-\(provider.rawValue)",
                rawTranscript: "raw dictation",
                wavAudioData: nil,
            )
            #expect(req.httpMethod == "POST")
            #expect(req.url == KeyboardPolishService.endpointURL(for: plan, account: account, credential: cred))
            let bodyData = try #require(req.httpBody)
            let bodyJSON = try #require((try JSONSerialization.jsonObject(with: bodyData)) as? [String: Any])
            #expect((bodyJSON["model"] as? String)?.isEmpty == false)

            let samplePayload: Data = switch plan.wireProtocol {
            case .googleInteractions:
                Data("event: content.delta\ndata: {\"event_type\":\"content.delta\",\"delta\":{\"type\":\"text\",\"text\":\"OK \(provider.rawValue)\"}}\n\n".utf8)
            case .anthropicMessages:
                Data("{\"content\":[{\"type\":\"text\",\"text\":\"OK \(provider.rawValue)\"}]}".utf8)
            case .openAIResponses:
                Data("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"OK \(provider.rawValue)\"}\n\n".utf8)
            case .openAIChatCompletions:
                Data("{\"choices\":[{\"message\":{\"content\":\"OK \(provider.rawValue)\"}}]}".utf8)
            case .traeUtilsChat:
                Data("event: output\ndata: {\"response\":\"OK \(provider.rawValue)\"}\n\nevent: done\ndata: {}\n\n".utf8)
            }
            #expect(KeyboardPolishService.extractText(from: samplePayload, wire: plan.wireProtocol) == "OK \(provider.rawValue)")
        }

        // 2. Trae llm_utils_chat envelope & SSE event: output.
        let traeAccount = makeSampleAccount(id: "trae-cn", provider: .trae, region: "china")
        var traeCred = makeSampleStoredCredential(provider: "trae", access: "trae-jwt")
        traeCred.kwwkStoreID = "trae"
        let traePlan = KeyboardModelRouter.selectPlan(for: traeAccount, audioByteCount: 0, audioDurationSeconds: 0)
        let traeReq = try KeyboardPolishService.buildRequest(
            plan: traePlan,
            account: traeAccount,
            credential: traeCred,
            token: "trae-jwt",
            rawTranscript: "hello trae",
            wavAudioData: nil,
        )
        #expect(traeReq.url?.absoluteString == "https://trae-api-cn.mchost.guru/api/agent/v3/llm_utils_chat")
        #expect(traeReq.value(forHTTPHeaderField: "Authorization") == "Cloud-IDE-JWT trae-jwt")
        let traeBody = try #require(traeReq.httpBody)
        let traeJSON = try #require(try JSONSerialization.jsonObject(with: traeBody) as? [String: Any])
        #expect(traeJSON["function"] as? String == "solo_work_remote")
        #expect(traeJSON["app_id"] as? String == "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8")
        #expect(traeJSON["stream"] as? Bool == true)
        let traeSSE = Data("event: output\ndata: {\"response\":\"Hello \"}\n\nevent: output\ndata: {\"response\":\"Trae!\"}\n\nevent: done\ndata: {}\n\n".utf8)
        #expect(KeyboardPolishService.extractText(from: traeSSE, wire: .traeUtilsChat) == "Hello Trae!")

        // 3. ChatGPT: non-reasoning models omit "reasoning"; reasoning models include {"effort": "low"}.
        let chatCred = makeSampleStoredCredential(provider: "chatgpt")
        for nonReasoningModel in ["gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o-mini"] {
            let acct = makeSampleAccount(provider: .chatGPT, models: [makeSampleModel(nonReasoningModel)])
            let plan = KeyboardModelRouter.selectPlan(for: acct, audioByteCount: 0, audioDurationSeconds: 0)
            #expect(!plan.lowReasoningEffort)
            let forcedPlan = KeyboardExecutionPlan(
                provider: .chatGPT,
                modelIdentifier: nonReasoningModel,
                wireProtocol: .openAIResponses,
                usesNativeAudio: false,
                lowReasoningEffort: true,
            )
            let req = try KeyboardPolishService.buildRequest(
                plan: forcedPlan,
                account: acct,
                credential: chatCred,
                token: "tok",
                rawTranscript: "hi",
                wavAudioData: nil,
            )
            let reqBody = try #require(req.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
            #expect(json["reasoning"] == nil, "\(nonReasoningModel) must never send reasoning")
        }
        for reasoningModel in ["gpt-5.4-mini", "o3-mini"] {
            let acct = makeSampleAccount(provider: .chatGPT, models: [makeSampleModel(reasoningModel)])
            let plan = KeyboardModelRouter.selectPlan(for: acct, audioByteCount: 0, audioDurationSeconds: 0)
            #expect(plan.lowReasoningEffort)
            let req = try KeyboardPolishService.buildRequest(
                plan: plan,
                account: acct,
                credential: chatCred,
                token: "tok",
                rawTranscript: "hi",
                wavAudioData: nil,
            )
            let reqBody = try #require(req.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
            let reasoning = try #require(json["reasoning"] as? [String: Any])
            #expect(reasoning["effort"] as? String == "low")
        }

        // 4. Kimi Code OAuth: max_tokens == 4096 and adaptive thinking (never max_tokens == budget_tokens).
        let kimiAcct = makeSampleAccount(provider: .kimiCode, region: "china", models: [makeSampleModel("k3.2-flash")])
        var kimiCred = makeSampleStoredCredential(provider: "kimi-code")
        kimiCred.kwwkStoreID = "kimi-coding"
        let kimiPlan = KeyboardModelRouter.selectPlan(for: kimiAcct, audioByteCount: 0, audioDurationSeconds: 0, hasKWWKCredentials: true)
        let kimiReq = try KeyboardPolishService.buildRequest(
            plan: kimiPlan,
            account: kimiAcct,
            credential: kimiCred,
            token: "tok",
            rawTranscript: "hi kimi",
            wavAudioData: nil,
        )
        let kimiBody = try #require(kimiReq.httpBody)
        let kimiJSON = try #require(try JSONSerialization.jsonObject(with: kimiBody) as? [String: Any])
        let kimiMaxTokens = try #require(kimiJSON["max_tokens"] as? Int)
        #expect(kimiMaxTokens == 4096)
        let kimiThinking = try #require(kimiJSON["thinking"] as? [String: Any])
        #expect(kimiThinking["type"] as? String == "adaptive")
        if let budget = kimiThinking["budget_tokens"] as? Int {
            #expect(kimiMaxTokens > budget)
        }

        // 5. Google AI Ultra: gemini-2.5-flash omits thinking_level; gemini-3.5-flash sets minimal; SSE parses step.delta, content.delta, and interaction.completed (skipping thoughts).
        let googleCred = makeSampleStoredCredential(provider: "google-ai-ultra")
        let g25Acct = makeSampleAccount(provider: .googleAIUltra, models: [makeSampleModel("gemini-2.5-flash")])
        let g25Plan = KeyboardModelRouter.selectPlan(for: g25Acct, audioByteCount: 0, audioDurationSeconds: 0)
        let g25Req = try KeyboardPolishService.buildRequest(
            plan: g25Plan,
            account: g25Acct,
            credential: googleCred,
            token: "tok",
            rawTranscript: "hi",
            wavAudioData: nil,
        )
        let g25Body = try #require(g25Req.httpBody)
        let g25JSON = try #require(try JSONSerialization.jsonObject(with: g25Body) as? [String: Any])
        let g25Gen = try #require(g25JSON["generation_config"] as? [String: Any])
        #expect(g25Gen["thinking_level"] == nil)

        let g35Acct = makeSampleAccount(provider: .googleAIUltra, models: [makeSampleModel("gemini-3.5-flash")])
        let g35Plan = KeyboardModelRouter.selectPlan(for: g35Acct, audioByteCount: 0, audioDurationSeconds: 0)
        let g35Req = try KeyboardPolishService.buildRequest(
            plan: g35Plan,
            account: g35Acct,
            credential: googleCred,
            token: "tok",
            rawTranscript: "hi",
            wavAudioData: nil,
        )
        let g35Body = try #require(g35Req.httpBody)
        let g35JSON = try #require(try JSONSerialization.jsonObject(with: g35Body) as? [String: Any])
        let g35Gen = try #require(g35JSON["generation_config"] as? [String: Any])
        #expect(g35Gen["thinking_level"] as? String == "minimal")

        let stepDeltaSSE = Data("""
        event: step.delta
        data: {"event_type":"step.delta","delta":{"type":"thought","text":"hidden reasoning"}}

        event: step.delta
        data: {"event_type":"step.delta","delta":{"type":"text","text":"Step "}}

        event: content.delta
        data: {"event_type":"content.delta","delta":{"type":"text","text":"Content."}}

        """.utf8)
        #expect(KeyboardPolishService.extractText(from: stepDeltaSSE, wire: .googleInteractions) == "Step Content.")

        let completedSSE = Data("""
        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"outputs":[{"type":"thought","text":"secret chain"},{"type":"thought_summary","text":"summary"},{"type":"text","text":"Final completed answer."}]}}

        """.utf8)
        #expect(KeyboardPolishService.extractText(from: completedSSE, wire: .googleInteractions) == "Final completed answer.")

        // 6. GitHub Copilot refresh uses "Authorization: token <gho_...>" (NOT Bearer).
        let copilotStore = KeyboardMemoryCredentialStore()
        try copilotStore.save(
            makeSampleStoredCredential(
                provider: "github-copilot",
                access: "old-copilot",
                refresh: "gho_sample_refresh_token",
                expiresAt: Date.now.addingTimeInterval(-60),
            ),
            for: "copilot-acct",
        )
        let capturedCopilotAuth = OSAllocatedUnfairLock<String?>(initialState: nil)
        let copilotManager = KeyboardCredentialManager(
            store: copilotStore,
            lockDirectory: nil,
            httpExecutor: { request in
                capturedCopilotAuth.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
                let json = #"{"token":"fresh-copilot-tok","expires_at":2000000000,"endpoints":{"api":"https://api.business.githubcopilot.com"}}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )
        let refreshedCopilot = try await copilotManager.validCredential(for: "copilot-acct", provider: .githubCopilot)
        #expect(capturedCopilotAuth.withLock { $0 } == "token gho_sample_refresh_token")
        #expect(refreshedCopilot.tokens?.access == "fresh-copilot-tok")
        #expect(refreshedCopilot.kwwkCredentials?.extras["endpoint"]?.stringValue == "https://api.business.githubcopilot.com")

        // 7. WorkBuddy China vs Global URL & headers agree consistently.
        let wbChinaByRegion = makeSampleAccount(provider: .workBuddy, region: "china")
        var wbChinaRegionCred = makeSampleStoredCredential(provider: "workbuddy")
        wbChinaRegionCred.kwwkStoreID = nil
        let wbPlan = KeyboardModelRouter.selectPlan(for: wbChinaByRegion, audioByteCount: 0, audioDurationSeconds: 0)
        let wbCNReq1 = try KeyboardPolishService.buildRequest(
            plan: wbPlan,
            account: wbChinaByRegion,
            credential: wbChinaRegionCred,
            token: "tok",
            rawTranscript: "hi",
            wavAudioData: nil,
        )
        #expect(wbCNReq1.url?.absoluteString == "https://copilot.tencent.com/v2/chat/completions")
        #expect(wbCNReq1.value(forHTTPHeaderField: "X-Domain") == "copilot.tencent.com")
        #expect(wbCNReq1.value(forHTTPHeaderField: "X-Agent-Type") == nil)

        let wbChinaByStoreID = makeSampleAccount(provider: .workBuddy, region: nil)
        var wbChinaStoreCred = makeSampleStoredCredential(provider: "workbuddy")
        wbChinaStoreCred.kwwkStoreID = "workbuddy"
        let wbCNReq2 = try KeyboardPolishService.buildRequest(
            plan: wbPlan,
            account: wbChinaByStoreID,
            credential: wbChinaStoreCred,
            token: "tok",
            rawTranscript: "hi",
            wavAudioData: nil,
        )
        #expect(wbCNReq2.url?.absoluteString == "https://copilot.tencent.com/v2/chat/completions")
        #expect(wbCNReq2.value(forHTTPHeaderField: "X-Domain") == "copilot.tencent.com")
        #expect(wbCNReq2.value(forHTTPHeaderField: "X-Agent-Type") == nil)

        let wbGlobal = makeSampleAccount(provider: .workBuddy, region: "global")
        var wbGlobalCred = makeSampleStoredCredential(provider: "workbuddy")
        wbGlobalCred.kwwkStoreID = "workbuddy-intl"
        let wbGlobalReq = try KeyboardPolishService.buildRequest(
            plan: wbPlan,
            account: wbGlobal,
            credential: wbGlobalCred,
            token: "tok",
            rawTranscript: "hi",
            wavAudioData: nil,
        )
        #expect(wbGlobalReq.url?.absoluteString == "https://www.workbuddy.ai/v2/chat/completions")
        #expect(wbGlobalReq.value(forHTTPHeaderField: "X-Domain") == "www.workbuddy.ai")
        #expect(wbGlobalReq.value(forHTTPHeaderField: "X-Agent-Type") == "main")

        // 8. Claude OAuth URL has no ?beta=true and carries required headers.
        let claudeAcct = makeSampleAccount(provider: .claude)
        let claudeCred = makeSampleStoredCredential(provider: "anthropic")
        let claudePlan = KeyboardModelRouter.selectPlan(for: claudeAcct, audioByteCount: 0, audioDurationSeconds: 0)
        let claudeReq = try KeyboardPolishService.buildRequest(
            plan: claudePlan,
            account: claudeAcct,
            credential: claudeCred,
            token: "claude-tok",
            rawTranscript: "hi claude",
            wavAudioData: nil,
        )
        #expect(claudeReq.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(claudeReq.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(claudeReq.value(forHTTPHeaderField: "anthropic-beta") == "claude-code-20250219,oauth-2025-04-20")
        #expect(claudeReq.value(forHTTPHeaderField: "x-app") == "cli")
        #expect(claudeReq.value(forHTTPHeaderField: "Authorization") == "Bearer claude-tok")

        // 9. OpenRouter HTTP 200 embedded 402 error classifies as .quotaOrRateLimited.
        let orStore = KeyboardMemoryCredentialStore()
        let orAcct = makeSampleAccount(id: "or-acct", provider: .openRouter)
        try orStore.save(makeSampleStoredCredential(provider: "openrouter", access: "or-tok", refresh: nil), for: "or-acct")
        let orService = KeyboardPolishService(
            credentialManager: KeyboardCredentialManager(store: orStore, lockDirectory: nil),
            httpExecutor: { request in
                let body = #"{"error":{"code":402,"message":"Insufficient credits"}}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), resp)
            },
        )
        let orOutcome = await orService.polish(rawTranscript: "raw openrouter", wavAudioData: nil, audioDurationSeconds: 1, account: orAcct)
        #expect(orOutcome == .fallbackToRaw(text: "raw openrouter", reason: .quotaOrRateLimited))

        // 10. Dynamic appUserAgent returns non-empty FlowDown/<version>.
        let ua = KeyboardPolishService.appUserAgent
        #expect(ua.hasPrefix("FlowDown/"))
        #expect(ua.count > "FlowDown/".count)
    }

    @Test
    func `HTTP 403 returns quotaOrRateLimited without triggering OAuth refresh or mutating Keychain`() async throws {
        let store = KeyboardMemoryCredentialStore()
        let original = makeSampleStoredCredential(provider: "anthropic", access: "valid-token", refresh: "valid-refresh")
        try store.save(original, for: "claude-403")
        let account = makeSampleAccount(id: "claude-403", provider: .claude)

        let refreshCount = OSAllocatedUnfairLock(initialState: 0)
        let persistedCount = OSAllocatedUnfairLock(initialState: 0)
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                refreshCount.withLock { $0 += 1 }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
            onStatePersisted: { persistedCount.withLock { $0 += 1 } },
        )
        let service = KeyboardPolishService(
            credentialManager: manager,
            httpExecutor: { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"error":{"type":"permission_error"}}"#.utf8), resp)
            },
        )

        let outcome = await service.polish(rawTranscript: "keep untouched", wavAudioData: nil, audioDurationSeconds: 1, account: account)
        #expect(outcome == .fallbackToRaw(text: "keep untouched", reason: .quotaOrRateLimited))
        #expect(refreshCount.withLock { $0 } == 0)
        #expect(persistedCount.withLock { $0 } == 0)
        #expect(try store.credential(for: "claude-403") == original)
    }

    @Test
    func `unified 9s polish deadline shares a single timeout budget across slow OAuth refresh and slow polish request`() async throws {
        #expect(KeyboardPolishService.requestTimeoutSeconds == 9.0)

        let store = KeyboardMemoryCredentialStore()
        try store.save(
            makeSampleStoredCredential(
                provider: "anthropic",
                access: "expired-tok",
                refresh: "valid-ref",
                expiresAt: Date.now.addingTimeInterval(-60),
            ),
            for: "claude-deadline",
        )
        let account = makeSampleAccount(id: "claude-deadline", provider: .claude)

        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                try await Task.sleep(for: .milliseconds(160))
                let json = #"{"access_token":"fresh-tok","refresh_token":"valid-ref","expires_in":3600}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )

        // Total budget is 0.30s; refresh takes 0.16s and polish takes 0.24s.
        // Individually each is < 0.30s, so only a shared deadline forces .timedOut promptly.
        let service = KeyboardPolishService(
            credentialManager: manager,
            timeoutSeconds: 0.30,
            httpExecutor: { request in
                try await Task.sleep(for: .milliseconds(240))
                let body = #"{"content":[{"type":"text","text":"Should have timed out"}]}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), resp)
            },
        )

        let start = ContinuousClock.now
        let outcome = await service.polish(rawTranscript: "shared deadline draft", wavAudioData: nil, audioDurationSeconds: 1, account: account)
        let elapsed = start.duration(to: ContinuousClock.now)

        #expect(outcome == .fallbackToRaw(text: "shared deadline draft", reason: .timedOut))
        #expect(elapsed < .milliseconds(550))
    }

    // MARK: - 9. WebViewAudioCapture, SystemSpeechTranscriber, WAV Cap & Coordinator Lifecycle Regressions

    @Test
    @MainActor
    func `WebViewAudioCapture resolves handshake on stopCapture and deinit, ignores orphan started messages, restricts URLs to https capture origin, and avoids audio session deactivation before start`() async throws {
        func failureReason(_ result: Result<Void, KeyboardAudioCaptureFailure>) -> KeyboardAudioCaptureFailure? {
            if case let .failure(reason) = result { return reason }
            return nil
        }

        // 1. stopCapture() resolves pending beginHandshakeForTesting() immediately without hang or leak.
        let capture = WebViewAudioCapture()
        let handshakeTask = Task { @MainActor in
            await capture.beginHandshakeForTesting(timeoutSeconds: 10.0)
        }
        let registered = await waitUntil { capture.hasPendingHandshakeForTesting }
        #expect(registered)
        capture.stopCapture()
        let stopResult = await handshakeTask.value
        #expect(failureReason(stopResult) == .suspendedBySystem)
        #expect(!capture.hasPendingHandshakeForTesting)
        #expect(!capture.isCapturing)
        #expect(!capture.isHeartbeatActiveForTesting)

        // 2. deinit resolves any pending continuation cleanly without continuation misuse.
        let deinitResult: Result<Void, KeyboardAudioCaptureFailure> = await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                var ephemeral: WebViewAudioCapture? = WebViewAudioCapture()
                _ = ephemeral?.registerHandshakeContinuationForTesting(continuation)
                ephemeral = nil
            }
        }
        #expect(failureReason(deinitResult) == .suspendedBySystem)

        // 3. Late/orphan "started" with mismatched or idle sessionId is ignored and never starts heartbeat.
        capture.handleScriptMessageBody(["type": "started", "sessionId": 999])
        #expect(!capture.isCapturing)
        #expect(!capture.isHeartbeatActiveForTesting)

        let mismatchTask = Task { @MainActor in
            await capture.beginHandshakeForTesting(timeoutSeconds: 5.0)
        }
        #expect(await waitUntil { capture.hasPendingHandshakeForTesting })
        let activeID = try #require(capture.activeSessionID)
        capture.handleScriptMessageBody(["type": "started", "sessionId": activeID + 10])
        #expect(capture.hasPendingHandshakeForTesting)
        #expect(!capture.isCapturing)
        #expect(!capture.isHeartbeatActiveForTesting)
        capture.stopCapture()
        #expect(failureReason(await mismatchTask.value) == .suspendedBySystem)

        // 4. URL and origin policy strictly requires https on flowdown-keyboard.invalid (or about:blank).
        #expect(WebViewAudioCapture.isAllowedCaptureURL(URL(string: "https://flowdown-keyboard.invalid/")!))
        #expect(WebViewAudioCapture.isAllowedCaptureURL(URL(string: "about:blank")!))
        #expect(!WebViewAudioCapture.isAllowedCaptureURL(URL(string: "http://flowdown-keyboard.invalid/")!))
        #expect(!WebViewAudioCapture.isAllowedCaptureURL(URL(string: "https://example.com/")!))
        #expect(!WebViewAudioCapture.isAllowedCaptureURL(URL(string: "https://evil.flowdown-keyboard.invalid/")!))
        #expect(WebViewAudioCapture.isAllowedMediaOrigin(protocol: "https", host: "flowdown-keyboard.invalid"))
        #expect(!WebViewAudioCapture.isAllowedMediaOrigin(protocol: "http", host: "flowdown-keyboard.invalid"))
        #expect(!WebViewAudioCapture.isAllowedMediaOrigin(protocol: "https", host: "example.com"))

        // 5. stopCapture() before any start never activates audio session.
        let untouched = WebViewAudioCapture()
        untouched.stopCapture()
        #expect(!untouched.didActivateAudioSessionForTesting)
    }

    @Test
    func `SystemSpeechTranscriber preferredSpeechLocale maps regionless zh-Hans and zh-Hant to regional Chinese locales instead of English`() {
        let supported = Set(["en-US", "zh-CN", "zh-TW", "zh-HK", "ja-JP"].map(Locale.init(identifier:)))

        let hans = SystemSpeechTranscriber.preferredSpeechLocale(
            preferredLanguages: ["zh-Hans", "en-US"],
            currentLocale: Locale(identifier: "en_US"),
            supportedLocales: supported,
        )
        #expect(hans.identifier == "zh-CN")

        let hantTW = SystemSpeechTranscriber.preferredSpeechLocale(
            preferredLanguages: ["zh-Hant", "en-US"],
            currentLocale: Locale(identifier: "en_US"),
            supportedLocales: supported,
        )
        #expect(hantTW.identifier == "zh-TW")

        let hantHK = SystemSpeechTranscriber.preferredSpeechLocale(
            preferredLanguages: ["zh-Hant", "en-US"],
            currentLocale: Locale(identifier: "en_HK"),
            supportedLocales: supported,
        )
        #expect(hantHK.identifier == "zh-HK")
    }

    @Test
    func `KeyboardWAVRecorder enforces even-aligned maxPCMByteCount cap, handles unaligned odd-offset slices, and recovery store purges empty-text orphan WAV`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-wav-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeyboardRecoveryStore(directoryURL: dir)
        let wavURL = try #require(store.recoveryWAVURL)
        let textURL = try #require(store.recoveryTextURL)

        // Odd cap 1001 rounds down to even-aligned 1000 bytes.
        let recorder = try KeyboardWAVRecorder(fileURL: wavURL, patchIntervalSeconds: 0.0, maxPCMByteCount: 1001)
        recorder.appendPCM16(Data(repeating: 0x11, count: 600))
        #expect(!recorder.isAtCapacity)
        #expect(recorder.writtenPCMByteCount == 600)

        recorder.appendPCM16(Data(repeating: 0x22, count: 600))
        #expect(recorder.isAtCapacity)
        #expect(recorder.writtenPCMByteCount == 1000)
        #expect(recorder.writtenPCMByteCount.isMultiple(of: 2))

        recorder.appendPCM16(Data(repeating: 0x33, count: 600))
        #expect(recorder.writtenPCMByteCount == 1000)
        recorder.finish()

        let finalData = try Data(contentsOf: wavURL)
        #expect(finalData.count == KeyboardWAVRecorder.headerByteCount + 1000)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: finalData) == 1000)

        // Unaligned odd-offset Data slice (sharing parent buffer at startIndex == 1) computes RMS safely.
        var padded = Data([0xAA])
        for i in 0 ..< 400 {
            var sample = Int16(i.isMultiple(of: 2) ? 14_000 : -14_000).littleEndian
            withUnsafeBytes(of: &sample) { padded.append(contentsOf: $0) }
        }
        padded.append(0xBB)
        let oddSlice = padded[1 ..< padded.count]
        #expect(oddSlice.startIndex == 1)
        #expect(KeyboardWAVRecorder.normalizedLevel(forPCM16: oddSlice) > 0.5)

        // Empty recovery.txt with orphan recovery.wav returns nil and removes orphan files.
        try Data("   \n".utf8).write(to: textURL)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))
        #expect(store.loadPendingDraft(now: .now) == nil)
        #expect(!FileManager.default.fileExists(atPath: wavURL.path))
        #expect(!FileManager.default.fileExists(atPath: textURL.path))

        // saveRecoveryTextImmediately persists synchronously for loadPendingDraft.
        store.saveRecoveryTextImmediately("Persisted synchronously")
        let loaded = try #require(store.loadPendingDraft(now: .now))
        #expect(loaded.text == "Persisted synchronously")
        #expect(loaded.wavFileName == nil)
    }

    @Test
    @MainActor
    func `double-tapping checkmark while speechTranscriber finish suspends inserts text exactly once`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-double-tap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "fd-kb-double-tap-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let startDone = AsyncLatch()
        let finishEntered = AsyncLatch()
        let releaseFinish = AsyncLatch()
        defer { releaseFinish.signal() }

        let proxy = MockKeyboardTextProxy()
        let audio = MockKeyboardAudioCapture()
        let stt = MockKeyboardSpeechTranscriber()
        stt.finalTextToReturn = "Insert once only"
        stt.onStartCompleted = { startDone.signal() }
        stt.onFinishEntered = { finishEntered.signal() }
        stt.finishWaitLatch = releaseFinish

        let view = FlowDownKeyboardView()
        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: audio,
            speechTranscriber: stt,
            polishService: MockKeyboardPolishService(),
            recoveryStore: KeyboardRecoveryStore(directoryURL: dir),
            credentialStore: KeyboardMemoryCredentialStore(),
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: proxy,
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()

        view.callbacks.onMicTap()
        await startDone.wait()
        #expect(coordinator.stateMachine.snapshot.visualState == .recording)

        view.callbacks.onFinishRecording()
        await finishEntered.wait()
        // Rapid second tap while finish() is still suspended.
        view.callbacks.onFinishRecording()
        releaseFinish.signal()

        #expect(await waitUntil { coordinator.stateMachine.snapshot.visualState == .ready })
        #expect(proxy.buffer == "Insert once only")
        #expect(proxy.insertedTexts == ["Insert once only"])
        #expect(stt.finishCallCount == 1)
    }

    @Test
    @MainActor
    func `handleWillDisappear during polishing cancels polish, persists raw recovery text, and restores bottom key interactivity`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-disappear-polish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "fd-kb-disappear-polish-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let credStore = KeyboardMemoryCredentialStore()
        let file = makeSampleManagedModelFile(objectId: "claude-disappear", provider: "anthropic", email: "a@example.com")
        try file.encode().write(to: dir.appendingPathComponent("claude-disappear.\(SmallFileKind.managedModel.fileExtension)"))
        try credStore.save(makeSampleStoredCredential(provider: "anthropic"), for: "claude-disappear")
        KeyboardPreferences.setCloudDisclosureAccepted(true, in: defaults)
        KeyboardPreferences.setSelectedAccountID("claude-disappear", in: defaults, notify: false)

        let startDone = AsyncLatch()
        let polishEntered = AsyncLatch()
        let releasePolish = AsyncLatch()
        defer { releasePolish.signal() }

        let proxy = MockKeyboardTextProxy()
        let audio = MockKeyboardAudioCapture()
        let stt = MockKeyboardSpeechTranscriber()
        stt.finalTextToReturn = "Raw draft preserved across disappear"
        stt.onStartCompleted = { startDone.signal() }
        let polish = MockKeyboardPolishService()
        polish.outcome = .polished("Late polish must be ignored")
        polish.onPolishEntered = { polishEntered.signal() }
        polish.polishWaitLatch = releasePolish

        let recoveryStore = KeyboardRecoveryStore(directoryURL: dir)
        let view = FlowDownKeyboardView()
        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: audio,
            speechTranscriber: stt,
            polishService: polish,
            recoveryStore: recoveryStore,
            credentialStore: credStore,
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: proxy,
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()

        view.callbacks.onMicTap()
        await startDone.wait()
        view.callbacks.onFinishRecording()
        await polishEntered.wait()

        #expect(coordinator.stateMachine.snapshot.visualState == .polishing)
        #expect(!coordinator.stateMachine.snapshot.areBottomKeysInteractive)

        coordinator.handleWillDisappear()

        #expect(coordinator.stateMachine.snapshot.visualState == .recover)
        #expect(coordinator.stateMachine.snapshot.areBottomKeysInteractive)
        #expect(recoveryStore.loadPendingDraft()?.text == "Raw draft preserved across disappear")
        #expect(coordinator.stateMachine.handleInsertKey(" ", using: proxy))
        #expect(proxy.buffer == " ")

        releasePolish.signal()
        try await Task.sleep(for: .milliseconds(30))
        #expect(proxy.buffer == " ")
    }

    @Test
    @MainActor
    func `handleWillDisappear during speechTranscriber finish discards late transcript without inserting into documentProxy`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-disappear-finish-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "fd-kb-disappear-finish-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let startDone = AsyncLatch()
        let finishEntered = AsyncLatch()
        let releaseFinish = AsyncLatch()
        defer { releaseFinish.signal() }

        let proxy = MockKeyboardTextProxy()
        let audio = MockKeyboardAudioCapture()
        let stt = MockKeyboardSpeechTranscriber()
        stt.finalTextToReturn = "Ghost late transcript"
        stt.onStartCompleted = { startDone.signal() }
        stt.onFinishEntered = { finishEntered.signal() }
        stt.finishWaitLatch = releaseFinish

        let view = FlowDownKeyboardView()
        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: audio,
            speechTranscriber: stt,
            polishService: MockKeyboardPolishService(),
            recoveryStore: KeyboardRecoveryStore(directoryURL: dir),
            credentialStore: KeyboardMemoryCredentialStore(),
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: proxy,
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()

        view.callbacks.onMicTap()
        await startDone.wait()
        view.callbacks.onFinishRecording()
        await finishEntered.wait()

        // Disappear while finish() is still awaiting completion.
        coordinator.handleWillDisappear()
        releaseFinish.signal()

        try await Task.sleep(for: .milliseconds(40))
        #expect(proxy.buffer.isEmpty)
        #expect(proxy.insertedTexts.isEmpty)
        #expect(coordinator.stateMachine.snapshot.visualState != .recording)
        #expect(coordinator.stateMachine.snapshot.visualState != .polishing)
    }

    @Test
    @MainActor
    func `late onInterrupted and onFailure callbacks during polishing are ignored and do not abort polishing`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-late-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "fd-kb-late-err-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let credStore = KeyboardMemoryCredentialStore()
        let file = makeSampleManagedModelFile(objectId: "claude-late", provider: "anthropic")
        try file.encode().write(to: dir.appendingPathComponent("claude-late.\(SmallFileKind.managedModel.fileExtension)"))
        try credStore.save(makeSampleStoredCredential(provider: "anthropic"), for: "claude-late")
        KeyboardPreferences.setCloudDisclosureAccepted(true, in: defaults)
        KeyboardPreferences.setSelectedAccountID("claude-late", in: defaults, notify: false)

        let startDone = AsyncLatch()
        let polishEntered = AsyncLatch()
        let releasePolish = AsyncLatch()
        defer { releasePolish.signal() }

        let proxy = MockKeyboardTextProxy()
        let audio = MockKeyboardAudioCapture()
        let stt = MockKeyboardSpeechTranscriber()
        stt.finalTextToReturn = "raw draft"
        stt.onStartCompleted = { startDone.signal() }
        let polish = MockKeyboardPolishService()
        polish.outcome = .polished("Polished result completed.")
        polish.onPolishEntered = { polishEntered.signal() }
        polish.polishWaitLatch = releasePolish

        let view = FlowDownKeyboardView()
        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: audio,
            speechTranscriber: stt,
            polishService: polish,
            recoveryStore: KeyboardRecoveryStore(directoryURL: dir),
            credentialStore: credStore,
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: proxy,
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()

        view.callbacks.onMicTap()
        await startDone.wait()
        view.callbacks.onFinishRecording()
        await polishEntered.wait()

        // Fire late audio capture errors/interruptions while polishing is in flight.
        audio.onInterrupted?(.suspendedBySystem)
        audio.onFailure?(.webContentTerminated)
        #expect(coordinator.stateMachine.snapshot.visualState == .polishing)

        releasePolish.signal()
        #expect(await waitUntil { coordinator.stateMachine.snapshot.visualState == .done })
        #expect(proxy.buffer == "Polished result completed.")
    }

    @Test
    @MainActor
    func `loadMultimodalWAVDataIfWithinLimits enforces 3_500_000 byte and 90 second caps before reading into memory`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-wav-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validURL = dir.appendingPathComponent("valid.wav")
        var validWAV = KeyboardWAVRecorder.makeHeader(dataByteCount: 1600)
        validWAV.append(Data(repeating: 0x01, count: 1600))
        try validWAV.write(to: validURL)

        let loaded = FlowDownKeyboardCoordinator.loadMultimodalWAVDataIfWithinLimits(
            url: validURL,
            durationSeconds: 10,
            processingMode: .nativeAudio,
        )
        #expect(loaded?.count == KeyboardWAVRecorder.headerByteCount + 1600)

        // Duration > 90s -> nil
        #expect(FlowDownKeyboardCoordinator.loadMultimodalWAVDataIfWithinLimits(
            url: validURL,
            durationSeconds: 90.1,
            processingMode: .nativeAudio,
        ) == nil)

        // Non-nativeAudio mode -> nil
        #expect(FlowDownKeyboardCoordinator.loadMultimodalWAVDataIfWithinLimits(
            url: validURL,
            durationSeconds: 10,
            processingMode: .textPolish,
        ) == nil)

        // File size > 3_500_000 bytes -> nil without loading file into memory
        let oversizedURL = dir.appendingPathComponent("oversized.wav")
        try KeyboardWAVRecorder.makeHeader(dataByteCount: 3_500_001 - UInt32(KeyboardWAVRecorder.headerByteCount)).write(to: oversizedURL)
        let handle = try FileHandle(forUpdating: oversizedURL)
        try handle.truncate(atOffset: 3_500_001)
        try handle.close()

        #expect(FlowDownKeyboardCoordinator.loadMultimodalWAVDataIfWithinLimits(
            url: oversizedURL,
            durationSeconds: 45,
            processingMode: .nativeAudio,
        ) == nil)
    }

    @Test
    @MainActor
    func `inline drawer 5_1_2_i first-cloud disclosure requires explicit confirmation before persisting selection`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-disclosure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "fd-kb-disclosure-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let credStore = KeyboardMemoryCredentialStore()
        let claudeFile = makeSampleManagedModelFile(objectId: "claude-consent", provider: "anthropic", email: "c@example.com")
        let chatFile = makeSampleManagedModelFile(objectId: "chat-consent", provider: "chatgpt", email: "g@example.com")
        try claudeFile.encode().write(to: dir.appendingPathComponent("claude-consent.\(SmallFileKind.managedModel.fileExtension)"))
        try chatFile.encode().write(to: dir.appendingPathComponent("chat-consent.\(SmallFileKind.managedModel.fileExtension)"))
        try credStore.save(makeSampleStoredCredential(provider: "anthropic"), for: "claude-consent")
        try credStore.save(makeSampleStoredCredential(provider: "chatgpt"), for: "chat-consent")

        let view = FlowDownKeyboardView()
        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: MockKeyboardAudioCapture(),
            speechTranscriber: MockKeyboardSpeechTranscriber(),
            polishService: MockKeyboardPolishService(),
            recoveryStore: KeyboardRecoveryStore(directoryURL: dir),
            credentialStore: credStore,
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: MockKeyboardTextProxy(),
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()

        let claudeOption = try #require(coordinator.stateMachine.snapshot.availableOptions.first { $0.id == "claude-consent" })
        let claudeAccount = try #require(claudeOption.account)
        let chatOption = try #require(coordinator.stateMachine.snapshot.availableOptions.first { $0.id == "chat-consent" })

        #expect(!KeyboardPreferences.hasAcceptedCloudDisclosure(in: defaults))
        view.callbacks.onOpenSwitcher()
        #expect(coordinator.stateMachine.snapshot.isSubscriptionDrawerOpen)

        // First cloud tap opens inline disclosure without persisting selection.
        view.callbacks.onSelectSubscription(claudeOption)
        #expect(coordinator.stateMachine.snapshot.pendingCloudDisclosureAccount == claudeAccount)
        #expect(coordinator.stateMachine.snapshot.selectedOption == .systemVoice)
        #expect(KeyboardPreferences.selectedAccountID(in: defaults) == nil)
        #expect(!KeyboardPreferences.hasAcceptedCloudDisclosure(in: defaults))
        #expect(!view.testDrawerConsentContainer.isHidden)

        // Cancel clears pending disclosure and keeps .systemVoice.
        view.callbacks.onCancelCloudDisclosure()
        #expect(coordinator.stateMachine.snapshot.pendingCloudDisclosureAccount == nil)
        #expect(coordinator.stateMachine.snapshot.selectedOption == .systemVoice)
        #expect(KeyboardPreferences.selectedAccountID(in: defaults) == nil)
        #expect(!KeyboardPreferences.hasAcceptedCloudDisclosure(in: defaults))
        #expect(view.testDrawerConsentContainer.isHidden)

        // Tapping again and choosing Continue accepts disclosure, persists selection, and closes drawer.
        view.callbacks.onSelectSubscription(claudeOption)
        view.callbacks.onConfirmCloudDisclosure()
        #expect(KeyboardPreferences.hasAcceptedCloudDisclosure(in: defaults))
        #expect(KeyboardPreferences.selectedAccountID(in: defaults) == "claude-consent")
        #expect(coordinator.stateMachine.snapshot.selectedOption == claudeOption)
        #expect(coordinator.stateMachine.snapshot.pendingCloudDisclosureAccount == nil)
        #expect(!coordinator.stateMachine.snapshot.isSubscriptionDrawerOpen)

        // Subsequent cloud switches apply directly without re-prompting.
        view.callbacks.onOpenSwitcher()
        view.callbacks.onSelectSubscription(chatOption)
        #expect(coordinator.stateMachine.snapshot.pendingCloudDisclosureAccount == nil)
        #expect(coordinator.stateMachine.snapshot.selectedOption == chatOption)
        #expect(KeyboardPreferences.selectedAccountID(in: defaults) == "chat-consent")
    }

    @Test
    @MainActor
    func `toggleRevertLastInsertion refuses to deleteBackward when textProxy has active selectedText`() {
        let proxy = MockKeyboardTextProxy()
        let sm = KeyboardStateMachine()
        proxy.buffer = "Prefix: "

        sm.enterPolishing(rawDraft: "raw text")
        sm.finishWithPolishedResult(
            rawText: "raw text",
            outcome: .polished("Polished text."),
            subscriptionName: "Claude",
            using: proxy,
        )
        #expect(sm.snapshot.visualState == .done)
        #expect(proxy.buffer == "Prefix: Polished text.")

        let deletesBefore = proxy.deleteBackwardCount
        proxy.selectedText = "keep"

        #expect(!sm.toggleRevertLastInsertion(using: proxy))
        #expect(proxy.deleteBackwardCount == deletesBefore)
        #expect(proxy.buffer == "Prefix: Polished text.")
        #expect(sm.snapshot.visualState == .ready)
        #expect(sm.snapshot.lastInsertion == nil)
    }

    @Test
    @MainActor
    func `KeyboardSetupStatus relies on readable AppleKeyboards and only falls back to lastActiveDate when AppleKeyboards is nil or empty`() {
        let stdSuite = "fd-kb-setup-std-\(UUID().uuidString)"
        let grpSuite = "fd-kb-setup-grp-\(UUID().uuidString)"
        let stdDefaults = UserDefaults(suiteName: stdSuite)!
        let grpDefaults = UserDefaults(suiteName: grpSuite)!
        defer {
            stdDefaults.removePersistentDomain(forName: stdSuite)
            grpDefaults.removePersistentDomain(forName: grpSuite)
        }

        // Record prior active observation and Full Access in shared defaults.
        KeyboardPreferences.recordExtensionObservation(hasFullAccess: true, in: grpDefaults, notify: false)
        #expect(KeyboardPreferences.lastActiveDate(in: grpDefaults) != nil)

        // 1. Readable AppleKeyboards without our bundle ID -> isKeyboardAdded == false even if lastActiveDate != nil.
        stdDefaults.set(["en_US@sw=QWERTY;hw=Automatic"], forKey: "AppleKeyboards")
        let removedStatus = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(!removedStatus.isKeyboardAdded)
        #expect(!removedStatus.hasFullAccess)
        #expect(!removedStatus.isReady)

        // 2. Readable AppleKeyboards containing our bundle ID -> isKeyboardAdded == true.
        stdDefaults.set(
            ["en_US@sw=QWERTY;hw=Automatic", KeyboardPreferences.keyboardBundleIdentifier],
            forKey: "AppleKeyboards",
        )
        let addedStatus = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(addedStatus.isKeyboardAdded)
        #expect(addedStatus.hasFullAccess)
        #expect(addedStatus.isReady)

        // 3. Nil AppleKeyboards falls back to lastActiveDate != nil.
        stdDefaults.removeObject(forKey: "AppleKeyboards")
        let nilFallback = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(nilFallback.isKeyboardAdded)

        // 4. Empty AppleKeyboards also falls back to lastActiveDate != nil.
        stdDefaults.set([String](), forKey: "AppleKeyboards")
        let emptyFallback = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(emptyFallback.isKeyboardAdded)

        // When lastActiveDate is absent, nil/empty AppleKeyboards reports false.
        KeyboardPreferences.reset(in: grpDefaults)
        let noActiveFallback = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(!noActiveFallback.isKeyboardAdded)
    }

    @Test
    @MainActor
    func `refreshEnvironment during active recording or polishing preserves in-flight recovery WAV even when recovery text is empty`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-refresh-wav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "fd-kb-refresh-wav-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let recoveryStore = KeyboardRecoveryStore(directoryURL: dir)
        let wavURL = try #require(recoveryStore.recoveryWAVURL)
        let textURL = try #require(recoveryStore.recoveryTextURL)

        let proxy = MockKeyboardTextProxy()
        let audio = MockKeyboardAudioCapture()
        let stt = MockKeyboardSpeechTranscriber()
        stt.finalTextToReturn = ""
        let polish = MockKeyboardPolishService()
        let view = FlowDownKeyboardView()

        let coordinator = FlowDownKeyboardCoordinator(
            keyboardView: view,
            audioCapture: audio,
            speechTranscriber: stt,
            polishService: polish,
            recoveryStore: recoveryStore,
            credentialStore: KeyboardMemoryCredentialStore(),
            subscriptionDirectory: dir,
            sharedDefaults: defaults,
            textProxy: proxy,
            hasFullAccessProvider: { true },
            needsInputModeSwitchKeyProvider: { false },
            openURLHandler: { _ in },
            advanceInputModeHandler: {},
        )
        coordinator.attachAndRefresh()

        // Start recording and write active PCM chunks before any recovery.txt is written.
        view.callbacks.onMicTap()
        #expect(await waitUntil { coordinator.stateMachine.snapshot.visualState == .recording })
        audio.onPCMChunk?(Data(count: 1600), 0.4)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))
        #expect(!FileManager.default.fileExists(atPath: textURL.path))

        // Cross-process Darwin notification triggers refreshEnvironment() mid-recording:
        // recovery.wav MUST survive untouched.
        coordinator.refreshEnvironment(clearFallback: false)
        #expect(coordinator.stateMachine.snapshot.visualState == .recording)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        // Also verify polishing state preserves an in-flight recovery.wav on refreshEnvironment().
        coordinator.stateMachine.enterPolishing(rawDraft: "")
        coordinator.refreshEnvironment(clearFallback: false)
        #expect(coordinator.stateMachine.snapshot.visualState == .polishing)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        coordinator.handleWillDisappear()
    }

    @Test
    func `CAS rejects concurrent sign-out during proactive early-refresh window instead of returning signed-out credential`() async throws {
        let store = KeyboardMemoryCredentialStore()
        // Expires in +60 s: unexpired yet inside the proactive early-refresh window (rejectedAccess == nil).
        try store.save(
            makeSampleStoredCredential(
                provider: "anthropic",
                access: "early-access",
                refresh: "early-refresh",
                expiresAt: Date.now.addingTimeInterval(60),
            ),
            for: "acct-early-signout",
        )

        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                // User signs out in main app while proactive refresh HTTP call is in flight.
                store.removeCredential(for: "acct-early-signout")
                let json = """
                {"access_token":"ghost-access","refresh_token":"ghost-refresh","expires_in":3600}
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )

        var caught: KeyboardCredentialError?
        do {
            _ = try await manager.validCredential(
                for: "acct-early-signout",
                provider: .claude,
                region: nil,
                replacing: nil,
            )
        } catch let error as KeyboardCredentialError {
            caught = error
        }

        #expect(caught == .signInRequired)
        #expect(try store.credential(for: "acct-early-signout") == nil)
    }

    @Test
    func `System speech stays on the device whenever the recognizer can`() {
        #expect(SystemSpeechTranscriber.makeLegacyRequest(supportsOnDeviceRecognition: true).requiresOnDeviceRecognition)
        #expect(!SystemSpeechTranscriber.makeLegacyRequest(supportsOnDeviceRecognition: false).requiresOnDeviceRecognition)
    }

    @Test
    func `Keyboard settings row says what is left to do`() {
        func value(added: Bool, fullAccess: Bool, opened: Bool) -> String {
            SettingController.SettingContent.KeyboardSettingsController.keyboardValue(
                for: KeyboardSetupStatus(isMicrophoneAuthorized: true, isKeyboardAdded: added, hasFullAccess: fullAccess),
                hasBeenOpened: opened,
            )
        }
        #expect(value(added: false, fullAccess: false, opened: false) == String(localized: "Set Up"))
        #expect(value(added: true, fullAccess: false, opened: false) == String(localized: "Added"))
        #expect(value(added: true, fullAccess: false, opened: true) == String(localized: "Set Up"))
        #expect(value(added: true, fullAccess: true, opened: true) == String(localized: "Ready"))
    }

    /// `.partial` and `.end` are results before and at a pause, `.final` is the last one.
    private enum SpeechResult { case partial(String), end(String), final(String) }

    private func transcript(_ results: SpeechResult...) -> SpeechTranscriptUpdate {
        var transcript = LegacySpeechTranscript()
        for result in results {
            switch result {
            case let .partial(text): transcript.receive(text, endsSegment: false, isFinal: false)
            case let .end(text): transcript.receive(text, endsSegment: true, isFinal: false)
            case let .final(text): transcript.receive(text, endsSegment: false, isFinal: true)
            }
        }
        return transcript.update
    }

    @Test
    func `Words before a pause are kept`() {
        #expect(transcript(.partial("你"), .end("你好"), .partial("今天"), .final("今天天气不错")).fullText == "你好今天天气不错")
        #expect(transcript(.end("Hello"), .partial("how"), .final("how are you")).fullText == "Hello how are you")
        #expect(transcript(.end("今天用"), .final("FlowDown")).fullText == "今天用 FlowDown")
        #expect(transcript(.end("안녕하세요"), .final("반갑습니다")).fullText == "안녕하세요 반갑습니다")
        #expect(transcript(.end("one"), .end("two"), .end("three"), .final("four")).fullText == "one two three four")
        // Begins like the text before the pause.
        #expect(transcript(.end("The"), .partial("There"), .final("There it is")).fullText == "The There it is")
        #expect(transcript(.end("我们走"), .partial("我"), .partial("我们走"), .final("我们走吧")).fullText == "我们走我们走吧")
    }

    @Test
    func `The part before a pause is stable and the rest is not`() {
        #expect(transcript(.end("Hello"), .partial("how are")) == SpeechTranscriptUpdate(stableText: "Hello", volatileText: " how are"))
        #expect(transcript(.partial("Hello")) == SpeechTranscriptUpdate(stableText: "", volatileText: "Hello"))
        #expect(transcript(.end("Hello"), .final("how")) == SpeechTranscriptUpdate(stableText: "Hello how", volatileText: ""))
    }

    @Test
    func `Nothing is repeated when the recognizer repeats it`() {
        // The last result is the last segment again.
        #expect(transcript(.end("Hello"), .end("how are you"), .final("How are you?")).fullText == "Hello How are you?")
        #expect(transcript(.end("你好"), .final("你好。")).fullText == "你好。")
        // Every result is the whole text.
        #expect(transcript(.partial("Hello"), .partial("Hello how"), .final("Hello, how are you")).fullText == "Hello, how are you")
        #expect(transcript(.end("你好"), .partial("你好，今天"), .final("你好，今天天气不错")).fullText == "你好，今天天气不错")
        #expect(transcript(.end("Hello"), .partial("how"), .final("Hello how are you")).fullText == "Hello how are you")
    }

    @Test
    func `Another beginning is a new segment, a correction is not`() {
        #expect(transcript(.partial("今天天气不错"), .partial("我"), .final("我们出去走走")).fullText == "今天天气不错我们出去走走")
        #expect(transcript(.partial("see you tomorrow"), .partial("and"), .final("and bring lunch")).fullText == "see you tomorrow and bring lunch")
        #expect(transcript(.partial("I scream"), .final("Ice cream")).fullText == "Ice cream")
        #expect(transcript(.partial("two thousand twenty six"), .final("2026")).fullText == "2026")
        #expect(transcript(.partial("two thousand twenty six is"), .final("2026 is")).fullText == "2026 is")
    }

    @Test
    func `Ending without a last result keeps every segment`() {
        #expect(transcript(.end("Hello"), .partial("how are")).fullText == "Hello how are")
        #expect(transcript(.end("Hello"), .partial("how are"), .final("")).fullText == "Hello how are")
        #expect(transcript(.end("Hello"), .partial("")).fullText == "Hello")
        #expect(transcript().fullText.isEmpty)
    }
}
