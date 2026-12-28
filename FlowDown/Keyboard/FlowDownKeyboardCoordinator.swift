import Foundation
import UIKit

/// Connects the keyboard view, the recording, and the services that turn it into text and edit the text.
@MainActor
final class FlowDownKeyboardCoordinator {
    static let noticeDuration: TimeInterval = 6

    let keyboardView: FlowDownKeyboardView
    let stateMachine = KeyboardStateMachine()

    private let audioCapture: any KeyboardAudioCapturing
    private let transcriber: KeyboardRecordingTranscriber
    private let textActionService: any KeyboardTextActing
    private let recoveryStore: KeyboardRecoveryStore
    private let accountsProvider: () -> [KeyboardSubscriptionAccount]
    private let textModelProvider: @MainActor () async -> KeyboardTextModel?
    private let sharedDefaults: UserDefaults?
    private let textProxy: any KeyboardTextDocumentProxy
    private let hasFullAccess: () -> Bool
    private let needsInputModeSwitchKey: () -> Bool
    private let openURL: (URL) -> Void
    private let advanceInputMode: () -> Void

    private var recorder: KeyboardWAVRecorder?
    private var recordingTimer: Timer?
    private var audioLevel: Float = 0
    /// Starting to record, transcribing, or editing. There is only ever one, and what an older one brings is dropped.
    private var work: Task<Void, Never>?
    private var noticeTimeout: Task<Void, Never>?
    private var didPressStartRecording = false
    /// What the circle said when it was touched. Lifting the finger does nothing else than that.
    private var touched: KeyboardViewSnapshot?
    private var recordingStartedAt = Date.distantPast
    /// Where the text being transcribed belongs.
    private var documentIdentifier: UUID?

    private var state: KeyboardVisualState { stateMachine.snapshot.state }

    init(
        keyboardView: FlowDownKeyboardView? = nil,
        audioCapture: (any KeyboardAudioCapturing)? = nil,
        transcriber: KeyboardRecordingTranscriber = KeyboardRecordingTranscriber(),
        textActionService: any KeyboardTextActing = KeyboardTextActionService(),
        recoveryStore: KeyboardRecoveryStore = KeyboardRecoveryStore(),
        accountsProvider: @escaping () -> [KeyboardSubscriptionAccount] = { KeyboardSubscriptionScanner.scanAccounts().accounts },
        textModelProvider: @escaping @MainActor () async -> KeyboardTextModel? = { await KeyboardServiceSelection.textModel() },
        sharedDefaults: UserDefaults? = AppGroup.sharedDefaults,
        textProxy: any KeyboardTextDocumentProxy,
        hasFullAccess: @escaping () -> Bool,
        needsInputModeSwitchKey: @escaping () -> Bool,
        openURL: @escaping (URL) -> Void,
        advanceInputMode: @escaping () -> Void,
    ) {
        self.keyboardView = keyboardView ?? FlowDownKeyboardView()
        self.audioCapture = audioCapture ?? WebViewAudioCapture()
        self.transcriber = transcriber
        self.textActionService = textActionService
        self.recoveryStore = recoveryStore
        self.accountsProvider = accountsProvider
        self.textModelProvider = textModelProvider
        self.sharedDefaults = sharedDefaults
        self.textProxy = textProxy
        self.hasFullAccess = hasFullAccess
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        self.openURL = openURL
        self.advanceInputMode = advanceInputMode
        connect()
    }

    deinit {
        recordingTimer?.invalidate()
        work?.cancel()
        noticeTimeout?.cancel()
    }

    private func connect() {
        stateMachine.onSnapshotChanged = { [weak self] in self?.keyboardView.apply(snapshot: $0) }

        audioCapture.onPCMChunk = { [weak self] data, level in self?.append(data, level: level) }
        audioCapture.onFailure = { [weak self] _ in self?.captureFailed() }
        audioCapture.onInterrupted = { [weak self] _ in self?.keepRecording() }

        keyboardView.callbacks.onPress = { [weak self] in self?.press() }
        keyboardView.callbacks.onRelease = { [weak self] wasHeld in self?.release(wasHeld: wasHeld) }
        keyboardView.callbacks.onActivate = { [weak self] in self?.activate() }
        keyboardView.callbacks.onCancel = { [weak self] in self?.cancel() }
        keyboardView.callbacks.onTextAction = { [weak self] in self?.edit($0) }
        keyboardView.callbacks.onUndo = { [weak self] in
            guard let self else { return }
            stateMachine.undo(using: textProxy)
        }
        keyboardView.callbacks.onSpace = { [weak self] in
            guard let self else { return }
            stateMachine.insertKey(" ", using: textProxy)
        }
        keyboardView.callbacks.onDelete = { [weak self] in
            guard let self else { return }
            stateMachine.deleteKey(using: textProxy)
        }
        keyboardView.callbacks.onReturn = { [weak self] in
            guard let self else { return }
            stateMachine.insertKey("\n", using: textProxy)
        }
        keyboardView.callbacks.onNextKeyboard = { [weak self] in self?.advanceInputMode() }
    }

    // MARK: - Appearing and disappearing

    func attach() {
        audioCapture.attach(to: keyboardView)
        appear()
    }

    func appear() {
        let hasFullAccess = hasFullAccess()
        KeyboardPreferences.recordExtensionObservation(hasFullAccess: hasFullAccess, in: sharedDefaults, notify: hasFullAccess)
        stateMachine.configure(
            hasFullAccess: hasFullAccess,
            pending: hasFullAccess ? recoveryStore.loadPending() : nil,
            needsInputModeSwitchKey: needsInputModeSwitchKey(),
            isAppearing: true,
        )
        syncDocument()
    }

    func syncDocument() {
        stateMachine.syncDocument(textProxy)
    }

    func documentDidChange() {
        stateMachine.documentDidChange(textProxy)
    }

    /// Dismissing the keyboard ends everything it was doing. A recording waits for the next time.
    func disappear() {
        didPressStartRecording = false
        touched = nil
        stateMachine.keyboardDidDisappear()
        switch state {
        case .recording: keepRecording()
        case .transcribing:
            work?.cancel()
            stateMachine.enter(.unfinished)
        case .editing:
            work?.cancel()
            stateMachine.failEditing(nil, using: textProxy)
        default:
            work?.cancel()
            show(nil)
        }
    }

    // MARK: - The circle

    /// Recording starts with the touch, so that no word is lost. Everything else waits until the finger is lifted.
    func press() {
        touched = stateMachine.snapshot
        didPressStartRecording = startsRecordingWhenTapped
        if didPressStartRecording { startRecording() }
    }

    func release(wasHeld: Bool) {
        defer { touched = nil }
        if didPressStartRecording {
            didPressStartRecording = false
            guard state == .recording else { return }
            if wasHeld {
                finishRecording()
            } else if touched?.notice == .speechNotAllowed {
                cancel()
                open("flowdown://settings/keyboard")
            }
        } else if let touched, touched.state == state, touched.notice == stateMachine.snapshot.notice {
            activate()
        }
    }

    private var startsRecordingWhenTapped: Bool {
        guard state == .ready else { return false }
        return switch stateMachine.snapshot.notice {
        // Holding records also while the hint is there. A tap opens Settings, as it says.
        case .none, .nothingHeard, .speechNotAllowed: true
        case .chooseModel, .editFailed(_, .offline), .editFailed(_, .signInExpired): false
        case .editFailed: true
        }
    }

    /// Does what the text below the circle says.
    func activate() {
        switch state {
        case .ready:
            switch stateMachine.snapshot.notice {
            case .chooseModel, .speechNotAllowed: open("flowdown://settings/keyboard")
            case let .editFailed(action, .offline): edit(action)
            case .editFailed(_, .signInExpired): open("flowdown://settings/keyboard")
            default: startRecording()
            }
        case .recording: finishRecording()
        case .transcribing, .editing: break
        case .retry(.signInExpired), .retry(.refused), .retry(.speechNotAllowed): open("flowdown://settings/keyboard")
        case .retry, .unfinished: transcribe()
        case .transcript:
            // Text that waited too long is gone, but its recording may still be there.
            guard case let .transcript(text) = recoveryStore.loadPending() else { return appear() }
            stateMachine.insertSpoken(text, using: textProxy)
            recoveryStore.clear()
        case .noFullAccess: open(UIApplication.openSettingsURLString)
        case .unavailable: open("flowdown://keyboard/record")
        }
    }

    private func open(_ link: String) {
        URL(string: link).map(openURL)
    }

    // MARK: - Recording

    private func startRecording() {
        guard hasFullAccess() else { return appear() }
        guard state == .ready else { return }
        noticeTimeout?.cancel()
        recoveryStore.clear()
        recorder = recoveryStore.recordingURL.flatMap { try? KeyboardWAVRecorder(fileURL: $0) }
        guard recorder != nil else { return stateMachine.enter(.unavailable) }
        audioLevel = 0
        recordingStartedAt = .now
        stateMachine.beginRecording()
        begin { [audioCapture] in
            let result = await audioCapture.startCapture()
            return { coordinator in
                switch result {
                case .success: coordinator.startTimer()
                case .failure: coordinator.captureFailed()
                }
            }
        }
    }

    /// Runs the one piece of work there is. Its result counts only if nothing else has begun and nobody cancelled.
    private func begin(_ operation: @escaping @MainActor () async -> @MainActor (FlowDownKeyboardCoordinator) -> Void) {
        work?.cancel()
        work = Task { [weak self] in
            let finish = await operation()
            guard !Task.isCancelled, let self else { return }
            finish(self)
        }
    }

    private func append(_ data: Data, level: Float) {
        guard state == .recording else { return }
        audioLevel = level
        recorder?.appendPCM16(data)
    }

    private func startTimer() {
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRecording() }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingTimer = timer
    }

    private func updateRecording() {
        guard state == .recording, let recorder else { return }
        stateMachine.updateRecording(seconds: Int(recorder.recordedDurationSeconds), audioLevel: audioLevel)
        if recorder.isAtCapacity { finishRecording() }
    }

    private func stopRecording() {
        work?.cancel()
        recordingTimer?.invalidate()
        recordingTimer = nil
        audioCapture.stopCapture()
        recorder?.close()
        recorder = nil
    }

    private func finishRecording() {
        stopRecording()
        guard case .recording = recoveryStore.loadPending() else {
            stateMachine.enter(.ready)
            // A touch too short to say anything needs no answer. After a longer one the microphone was not ready in time.
            if Date.now.timeIntervalSince(recordingStartedAt) > FlowDownKeyboardView.holdDuration { show(.nothingHeard) }
            return
        }
        transcribe()
    }

    /// The system took the microphone or the keyboard was dismissed: what was said until then stays.
    private func keepRecording() {
        guard state == .recording else { return }
        stopRecording()
        if case .recording = recoveryStore.loadPending() {
            stateMachine.enter(.unfinished)
        } else {
            stateMachine.enter(.ready)
        }
        syncDocument()
    }

    private func captureFailed() {
        guard state == .recording else { return }
        keepRecording()
        guard state == .ready else { return }
        stateMachine.enter(.unavailable)
    }

    private func cancel() {
        guard stateMachine.snapshot.showsCancel else { return }
        stopRecording()
        recoveryStore.clear()
        stateMachine.enter(.ready)
        syncDocument()
    }

    // MARK: - Transcription

    private func transcribe() {
        guard case let .recording(recording) = recoveryStore.loadPending() else {
            // FlowDown may have transcribed it in the meantime.
            stateMachine.enter(recoveryStore.loadPending() == nil ? .ready : .transcript)
            return syncDocument()
        }
        stateMachine.enter(.transcribing)
        documentIdentifier = textProxy.documentIdentifier
        let choice = KeyboardServiceSelection.transcription(among: accountsProvider(), in: sharedDefaults)
        begin { [transcriber] in
            let result = await transcriber.transcribe(recording, with: choice)
            return { $0.finishTranscription(with: result, by: choice) }
        }
    }

    private func finishTranscription(with result: Result<String, KeyboardServiceFailure>, by choice: KeyboardTranscriptionChoice) {
        guard state == .transcribing else { return }
        switch result {
        case let .success(text) where textProxy.documentIdentifier != documentIdentifier:
            // The person went to another text field, where nothing goes in by itself.
            recoveryStore.saveTranscript(text)
            if case .transcript = recoveryStore.loadPending() { stateMachine.enter(.transcript) } else { stateMachine.enter(.unfinished) }
        case let .success(text):
            stateMachine.insertSpoken(text, using: textProxy)
            recoveryStore.clear()
            if choice == .systemVoice { hintAtSpeechRecognition() }
        case .failure(.nothingHeard):
            recoveryStore.clear()
            stateMachine.enter(.ready)
            syncDocument()
            show(.nothingHeard)
        case let .failure(failure):
            stateMachine.enter(.retry(failure))
        }
    }

    /// Said once, when the text is already in. Whatever the person does next comes first.
    private func hintAtSpeechRecognition() {
        guard !KeyboardPreferences.hasShownSpeechHint(in: sharedDefaults) else { return }
        begin { [transcriber] in
            let isLanguageLeftOut = await transcriber.leavesOutLanguage()
            return {
                guard isLanguageLeftOut, $0.state == .ready, $0.stateMachine.snapshot.notice == nil else { return }
                $0.show(.speechNotAllowed)
                KeyboardPreferences.recordSpeechHint(in: $0.sharedDefaults)
            }
        }
    }

    // MARK: - Tidy and Translate

    private func edit(_ action: KeyboardTextAction) {
        guard let text = stateMachine.beginEditing(action, using: textProxy) else { return }
        let instructions = action.instructions()
        begin { [textActionService, textModelProvider] in
            guard let model = await textModelProvider() else { return { $0.finishEditing(action, with: nil) } }
            let result = await textActionService.edit(text, instructions: instructions, model: model)
            return { $0.finishEditing(action, with: result) }
        }
    }

    /// Without a model there is no result.
    private func finishEditing(_ action: KeyboardTextAction, with result: Result<String, KeyboardServiceFailure>?) {
        guard case .editing = state else { return }
        switch result {
        case let .success(text):
            stateMachine.finishEditing(with: text, using: textProxy)
        case let .failure(failure):
            stateMachine.failEditing(nil, using: textProxy)
            show(.editFailed(action, failure))
        case nil:
            stateMachine.failEditing(nil, using: textProxy)
            show(.chooseModel)
        }
    }

    private func show(_ notice: KeyboardNotice?) {
        noticeTimeout?.cancel()
        stateMachine.show(notice)
        guard notice != nil else { return }
        noticeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.noticeDuration))
            guard !Task.isCancelled else { return }
            self?.stateMachine.show(nil)
        }
    }
}
