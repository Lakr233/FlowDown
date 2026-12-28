import Foundation
import Storage
import UIKit

/// Coordinates the keyboard view, state machine, WebKit audio bridge, system STT, incremental WAV
/// recovery storage, and lightweight subscription polishing inside `FlowDownKeyboard` (and unit tests).
@MainActor
final class FlowDownKeyboardCoordinator {
    let keyboardView: FlowDownKeyboardView
    let stateMachine: KeyboardStateMachine

    private let audioCapture: any KeyboardAudioCapturing
    private let speechTranscriber: any KeyboardSpeechTranscribing
    private let polishService: any KeyboardPolishServing
    private let recoveryStore: KeyboardRecoveryStore
    private let credentialStore: any KeyboardCredentialStoring
    private let subscriptionDirectory: URL?
    private let sharedDefaults: UserDefaults?
    private let textProxy: any KeyboardTextDocumentProxy
    private let openURLHandler: (URL) -> Void
    private let advanceInputModeHandler: () -> Void
    private let hasFullAccessProvider: () -> Bool
    private let needsInputModeSwitchKeyProvider: () -> Bool

    private var wavRecorder: KeyboardWAVRecorder?
    private var recordingTimer: Timer?
    private var recordingStartedAt: Date?
    private var activePolishTask: Task<Void, Never>?
    private var lastAudioLevel: Float = 0
    private var latestRawTranscript: String = ""
    private var settingsObserver: FileProviderDarwinNotify.Observer?
    private var subscriptionObserver: FileProviderDarwinNotify.Observer?

    init(
        keyboardView: FlowDownKeyboardView? = nil,
        stateMachine: KeyboardStateMachine? = nil,
        audioCapture: (any KeyboardAudioCapturing)? = nil,
        speechTranscriber: any KeyboardSpeechTranscribing = SystemSpeechTranscriber(),
        polishService: any KeyboardPolishServing = KeyboardPolishService(),
        recoveryStore: KeyboardRecoveryStore = KeyboardRecoveryStore(),
        credentialStore: any KeyboardCredentialStoring = KeyboardKeychainCredentialStore.shared,
        subscriptionDirectory: URL? = AppGroup.sharedSubscriptionAccountsURL,
        sharedDefaults: UserDefaults? = AppGroup.sharedDefaults,
        textProxy: any KeyboardTextDocumentProxy,
        hasFullAccessProvider: @escaping () -> Bool,
        needsInputModeSwitchKeyProvider: @escaping () -> Bool,
        openURLHandler: @escaping (URL) -> Void,
        advanceInputModeHandler: @escaping () -> Void,
    ) {
        self.keyboardView = keyboardView ?? FlowDownKeyboardView()
        self.stateMachine = stateMachine ?? KeyboardStateMachine()
        self.audioCapture = audioCapture ?? WebViewAudioCapture()
        self.speechTranscriber = speechTranscriber
        self.polishService = polishService
        self.recoveryStore = recoveryStore
        self.credentialStore = credentialStore
        self.subscriptionDirectory = subscriptionDirectory
        self.sharedDefaults = sharedDefaults
        self.textProxy = textProxy
        self.hasFullAccessProvider = hasFullAccessProvider
        self.needsInputModeSwitchKeyProvider = needsInputModeSwitchKeyProvider
        self.openURLHandler = openURLHandler
        self.advanceInputModeHandler = advanceInputModeHandler

        bindCallbacks()
    }

    deinit {
        recordingTimer?.invalidate()
        activePolishTask?.cancel()
    }

    func attachAndRefresh() {
        audioCapture.attach(to: keyboardView)
        refreshEnvironment(clearFallback: true)
        startCrossProcessObservers()
    }

    func refreshEnvironment(clearFallback: Bool = true) {
        let fullAccess = hasFullAccessProvider()
        KeyboardPreferences.recordExtensionObservation(
            hasFullAccess: fullAccess,
            in: sharedDefaults,
            notify: fullAccess,
        )

        let scan = fullAccess
            ? KeyboardSubscriptionScanner.scanAccounts(directory: subscriptionDirectory, credentialStore: credentialStore)
            : KeyboardSubscriptionScanResult(accounts: [], hasLockedCredentials: false)
        let savedID = KeyboardPreferences.selectedAccountID(in: sharedDefaults)
        let selected = KeyboardSubscriptionScanner.resolveSelectedOption(selectedAccountID: savedID, in: scan)
        let pending = fullAccess ? recoveryStore.loadPendingDraft() : nil

        stateMachine.configureEnvironment(
            hasFullAccess: fullAccess,
            options: scan.allOptions,
            selectedOption: selected,
            pendingRecovery: pending,
            needsInputModeSwitchKey: needsInputModeSwitchKeyProvider(),
            clearFallback: clearFallback,
        )
        syncDocumentState()
    }

    func syncDocumentState() {
        stateMachine.updateDocumentState(
            hasText: textProxy.hasText,
            returnKeyType: textProxy.returnKeyType,
        )
    }

    func handleWillDisappear() {
        if stateMachine.snapshot.visualState == .recording {
            // Preserve recovery WAV & live transcript when dismissed unexpectedly mid-recording.
            stopCaptureKeepingRecovery()
        } else {
            activePolishTask?.cancel()
            activePolishTask = nil
        }
    }

    // MARK: - Wiring

    private func bindCallbacks() {
        stateMachine.onSnapshotChanged = { [weak keyboardView] snapshot in
            keyboardView?.apply(snapshot: snapshot)
        }

        audioCapture.onPCMChunk = { [weak self] pcmData, level in
            Task { @MainActor [weak self] in
                self?.handlePCMChunk(pcmData, level: level)
            }
        }
        audioCapture.onFailure = { [weak self] failure in
            Task { @MainActor [weak self] in
                self?.handleCaptureFailure(failure)
            }
        }
        audioCapture.onInterrupted = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleCaptureInterrupted()
            }
        }

        keyboardView.callbacks.onOpenSwitcher = { [weak self] in
            self?.refreshEnvironment()
            self?.stateMachine.setSubscriptionDrawerOpen(true)
        }
        keyboardView.callbacks.onCloseSwitcher = { [weak self] in
            self?.stateMachine.setSubscriptionDrawerOpen(false)
        }
        keyboardView.callbacks.onSelectSubscription = { [weak self] option in
            guard let self else { return }
            KeyboardPreferences.setSelectedAccountID(option.account?.accountID, in: self.sharedDefaults)
            self.stateMachine.selectSubscription(option)
        }
        keyboardView.callbacks.onOpenSettings = { [weak self] in
            if let url = URL(string: "flowdown://settings/keyboard") {
                self?.openURLHandler(url)
            }
        }
        keyboardView.callbacks.onMicTap = { [weak self] in
            self?.startVoiceRecording()
        }
        keyboardView.callbacks.onMicHoldStart = { [weak self] in
            self?.startVoiceRecording()
        }
        keyboardView.callbacks.onMicHoldRelease = { [weak self] in
            if self?.stateMachine.snapshot.visualState == .recording {
                self?.finishVoiceRecording()
            }
        }
        keyboardView.callbacks.onCancelRecording = { [weak self] in
            self?.cancelVoiceRecording()
        }
        keyboardView.callbacks.onFinishRecording = { [weak self] in
            self?.finishVoiceRecording()
        }
        keyboardView.callbacks.onUseRawNow = { [weak self] in
            self?.useRawTextImmediately()
        }
        keyboardView.callbacks.onToggleRevert = { [weak self] in
            guard let self else { return }
            self.stateMachine.toggleRevertLastInsertion(using: self.textProxy)
        }
        keyboardView.callbacks.onOpenNoAccessSettings = { [weak self] in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                self?.openURLHandler(url)
            }
        }
        keyboardView.callbacks.onOpenFallbackInApp = { [weak self] in
            if let url = URL(string: "flowdown://keyboard/record") {
                self?.openURLHandler(url)
            }
        }
        keyboardView.callbacks.onApplyRecovery = { [weak self] in
            guard let self else { return }
            self.stateMachine.applyRecovery(using: self.textProxy)
            self.recoveryStore.clearRecoveryArtifacts()
        }
        keyboardView.callbacks.onDismissRecovery = { [weak self] in
            self?.recoveryStore.clearRecoveryArtifacts()
            self?.stateMachine.dismissRecovery()
        }
        keyboardView.callbacks.onInsertText = { [weak self] text in
            guard let self else { return }
            self.stateMachine.handleInsertKey(text, using: self.textProxy)
        }
        keyboardView.callbacks.onBackspace = { [weak self] in
            guard let self else { return }
            self.stateMachine.handleBackspaceKey(using: self.textProxy)
        }
        keyboardView.callbacks.onReturn = { [weak self] in
            guard let self else { return }
            self.stateMachine.handleReturnKey(using: self.textProxy)
        }
        keyboardView.callbacks.onNextKeyboard = { [weak self] in
            self?.advanceInputModeHandler()
        }
    }

    private func startCrossProcessObservers() {
        #if !targetEnvironment(macCatalyst)
            if settingsObserver == nil {
                settingsObserver = FileProviderDarwinNotify.Observer(name: AppGroup.keyboardSettingsDidChangeNotification) { [weak self] in
                    Task { @MainActor [weak self] in self?.refreshEnvironment(clearFallback: false) }
                }
            }
            if subscriptionObserver == nil {
                subscriptionObserver = FileProviderDarwinNotify.Observer(name: AppGroup.subscriptionStateDidChangeNotification) { [weak self] in
                    Task { @MainActor [weak self] in self?.refreshEnvironment(clearFallback: false) }
                }
            }
        #endif
    }

    // MARK: - Voice Recording Lifecycle

    private func startVoiceRecording() {
        guard hasFullAccessProvider() else {
            refreshEnvironment()
            return
        }
        guard stateMachine.snapshot.visualState != .recording,
              stateMachine.snapshot.visualState != .polishing
        else { return }

        recoveryStore.clearRecoveryArtifacts()
        latestRawTranscript = ""
        lastAudioLevel = 0
        stateMachine.beginRecording()

        if let wavURL = recoveryStore.recoveryWAVURL {
            wavRecorder = try? KeyboardWAVRecorder(fileURL: wavURL)
        } else {
            wavRecorder = nil
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let captureResult = await self.audioCapture.startCapture()
            guard self.stateMachine.snapshot.visualState == .recording else {
                self.audioCapture.stopCapture()
                self.wavRecorder?.close()
                self.wavRecorder = nil
                return
            }

            switch captureResult {
            case .success:
                self.startRecordingTimer()
                do {
                    try await self.speechTranscriber.start(
                        locale: SystemSpeechTranscriber.preferredSpeechLocale(),
                    ) { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self, self.stateMachine.snapshot.visualState == .recording else { return }
                            self.latestRawTranscript = update.fullText
                            self.recoveryStore.saveLiveRecoveryText(update.fullText)
                            self.stateMachine.updateLiveTranscript(stable: update.stableText, volatile: update.volatileText)
                        }
                    }
                } catch {
                    // If on-device STT cannot start while native audio subscription is selected, recording can still
                    // finish via WAV upload; for System Voice Only, surface fallback card cleanly.
                    if self.stateMachine.snapshot.selectedOption.processingMode == .systemOnly {
                        self.handleCaptureFailure(.lockdownOrUnavailable)
                    }
                }
            case let .failure(failure):
                self.handleCaptureFailure(failure)
            }
        }
    }

    private func handlePCMChunk(_ pcmData: Data, level: Float) {
        guard stateMachine.snapshot.visualState == .recording else { return }
        lastAudioLevel = level
        wavRecorder?.appendPCM16(pcmData)
        speechTranscriber.appendPCM16(pcmData, sampleRate: Double(KeyboardWAVRecorder.sampleRate))
        let elapsed = recordingStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        stateMachine.updateRecordingMetrics(seconds: elapsed, audioLevel: level)
    }

    private func finishVoiceRecording() {
        guard stateMachine.snapshot.visualState == .recording else { return }
        stopRecordingTimer()
        audioCapture.stopCapture()

        let recordedDuration = wavRecorder?.recordedDurationSeconds ?? 0
        let finishedWAVURL = wavRecorder?.finish()
        wavRecorder = nil
        let selectedOption = stateMachine.snapshot.selectedOption

        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalizedSystemText = await self.speechTranscriber.finish()
            let rawText = finalizedSystemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? self.latestRawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                : finalizedSystemText.trimmingCharacters(in: .whitespacesAndNewlines)

            switch selectedOption {
            case .systemVoice:
                self.recoveryStore.clearRecoveryArtifacts()
                self.stateMachine.finishWithSystemVoiceText(rawText, using: self.textProxy)

            case let .subscription(account):
                let wavData: Data? = if let finishedWAVURL, account.processingMode == .nativeAudio {
                    try? Data(contentsOf: finishedWAVURL)
                } else {
                    nil
                }
                guard !rawText.isEmpty || (wavData?.count ?? 0) > KeyboardWAVRecorder.headerByteCount else {
                    self.recoveryStore.clearRecoveryArtifacts()
                    self.stateMachine.cancelRecording()
                    return
                }

                self.latestRawTranscript = rawText
                self.stateMachine.enterPolishing(rawDraft: rawText)
                self.activePolishTask?.cancel()
                self.activePolishTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let outcome = await self.polishService.polish(
                        rawTranscript: rawText,
                        wavAudioData: wavData,
                        audioDurationSeconds: recordedDuration,
                        account: account,
                    )
                    guard !Task.isCancelled, self.stateMachine.snapshot.visualState == .polishing else { return }
                    self.recoveryStore.clearRecoveryArtifacts()
                    self.stateMachine.finishWithPolishedResult(
                        rawText: rawText,
                        outcome: outcome,
                        subscriptionName: account.displayName,
                        using: self.textProxy,
                    )
                }
            }
        }
    }

    private func cancelVoiceRecording() {
        stopRecordingTimer()
        audioCapture.stopCapture()
        wavRecorder?.close()
        wavRecorder = nil
        recoveryStore.clearRecoveryArtifacts()
        latestRawTranscript = ""
        Task { await speechTranscriber.cancel() }
        stateMachine.cancelRecording()
    }

    private func useRawTextImmediately() {
        activePolishTask?.cancel()
        activePolishTask = nil
        recoveryStore.clearRecoveryArtifacts()
        stateMachine.useRawImmediately(rawText: latestRawTranscript, using: textProxy)
    }

    private func stopCaptureKeepingRecovery() {
        stopRecordingTimer()
        audioCapture.stopCapture()
        _ = wavRecorder?.finish()
        wavRecorder = nil
        if !latestRawTranscript.isEmpty {
            recoveryStore.saveLiveRecoveryText(latestRawTranscript)
        }
        Task { await speechTranscriber.cancel() }
        if let pending = recoveryStore.loadPendingDraft() {
            stateMachine.enterRecovery(pending)
        } else {
            stateMachine.cancelRecording()
        }
    }

    private func handleCaptureInterrupted() {
        stopCaptureKeepingRecovery()
    }

    private func handleCaptureFailure(_ failure: KeyboardAudioCaptureFailure) {
        stopRecordingTimer()
        audioCapture.stopCapture()
        wavRecorder?.close()
        wavRecorder = nil
        Task { await speechTranscriber.cancel() }

        let reason: KeyboardFallbackReason = switch failure {
        case .insufficientMemory: .lowMemory
        case .permissionDenied: .microphonePermission
        case .handshakeTimeout: .handshakeTimeout
        case .lockdownOrUnavailable, .webContentTerminated, .suspendedBySystem: .lockdownOrUnavailable
        }
        stateMachine.enterFallback(reason: reason)
    }

    private func startRecordingTimer() {
        stopRecordingTimer()
        recordingStartedAt = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.stateMachine.snapshot.visualState == .recording else { return }
                let elapsed = self.recordingStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
                self.stateMachine.updateRecordingMetrics(seconds: elapsed, audioLevel: self.lastAudioLevel)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingTimer = timer
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartedAt = nil
    }
}
