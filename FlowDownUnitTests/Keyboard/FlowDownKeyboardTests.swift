import AVFAudio
@testable import FlowDown
import Foundation
import KWWKAI
import os
import Storage
import Testing
import UIKit

@MainActor
private final class MockKeyboardTextProxy: KeyboardTextDocumentProxy {
    var buffer: String = ""
    var returnKeyType: UIReturnKeyType = .default

    var documentContextBeforeInput: String? { buffer.isEmpty ? nil : buffer }
    var hasText: Bool { !buffer.isEmpty }

    func insertText(_ text: String) {
        buffer.append(text)
    }

    func deleteBackward() {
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

    func start(
        locale _: Locale,
        onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void,
    ) async throws {
        if let startError { throw startError }
        onUpdate(SpeechTranscriptUpdate(stableText: finalTextToReturn, volatileText: ""))
    }

    func appendPCM16(_: Data, sampleRate _: Double) {}

    func appendAudioBuffer(_: AVAudioPCMBuffer) {}

    func finish() async -> String {
        finalTextToReturn
    }

    func cancel() async {}
}

private final class MockKeyboardPolishService: KeyboardPolishServing, @unchecked Sendable {
    var outcome: KeyboardPolishOutcome = .polished("Polished output.")
    var delayNanoseconds: UInt64 = 0

    func polish(
        rawTranscript _: String,
        wavAudioData _: Data?,
        audioDurationSeconds _: TimeInterval,
        account _: KeyboardSubscriptionAccount,
    ) async -> KeyboardPolishOutcome {
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return outcome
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
}
