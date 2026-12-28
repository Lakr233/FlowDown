#if !targetEnvironment(macCatalyst)
    import AVFAudio
    import Combine
    import SnapKit
    import UIKit

    /// Records in FlowDown when the keyboard cannot, opened from the keyboard with `flowdown://keyboard/record`. The text
    /// goes to the clipboard and waits in the App Group for the keyboard, which inserts it.
    final class KeyboardFallbackRecordController: UIViewController, AVAudioRecorderDelegate {
        private enum Phase {
            case preparing
            case recording
            case transcribing
            /// The recording is still there and can be transcribed.
            case kept
            case finished
        }

        private let transcriber = KeyboardRecordingTranscriber()
        private let recoveryStore = KeyboardRecoveryStore()

        private var phase = Phase.preparing
        private var recorder: AVAudioRecorder?
        private var recordingID: Int?
        private var isClosed = false
        private var didActivateAudioSession = false
        private var startTask: Task<Void, Never>?
        private var finishTask: Task<Void, Never>?
        private var cancellables: Set<AnyCancellable> = []

        private var isControllerActive: Bool {
            !isClosed && !isBeingDismissed && (presentingViewController != nil || parent != nil)
        }

        private let titleLabel = UILabel()
        private let subtitleLabel = UILabel()
        private let transcriptView = UITextView()
        private let statusLabel = UILabel()
        private let spinner = UIActivityIndicatorView(style: .medium)
        private let actionButton = UIButton(type: .system)
        private let closeButton = UIButton(type: .system)

        deinit {
            startTask?.cancel()
            finishTask?.cancel()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            view.tintColor = .accent

            setupUI()
            observeSystem()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard phase == .preparing, !isClosed else { return }
            startRecording()
        }

        /// Opened from the keyboard once more, while the page still shows the last result.
        func recordAgainIfFinished() {
            guard phase == .finished, isControllerActive else { return }
            startRecording()
        }

        /// Not in `viewWillDisappear`, which also comes when a swipe down is not completed.
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard isBeingDismissed || isMovingFromParent else { return }
            teardownOnClose()
        }

        private func teardownOnClose() {
            guard !isClosed else { return }
            isClosed = true
            startTask?.cancel()
            startTask = nil
            finishTask?.cancel()
            finishTask = nil
            guard phase == .recording else { return }
            stopRecorder()
            // Removes a recording that is too short to hold words. Any other waits for the keyboard.
            _ = recoveryStore.loadPending()
        }

        private func observeSystem() {
            let center = NotificationCenter.default
            center.publisher(for: AVAudioSession.interruptionNotification)
                .filter { $0.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue }
                .ensureMainThread()
                .sink { [weak self] _ in self?.finishRecording() }
                .store(in: &cancellables)
            center.publisher(for: UIApplication.didEnterBackgroundNotification)
                .ensureMainThread()
                .sink { [weak self] _ in self?.keepRecording() }
                .store(in: &cancellables)
            center.publisher(for: UIApplication.willEnterForegroundNotification)
                .ensureMainThread()
                .sink { [weak self] _ in self?.closeIfTranscribedElsewhere() }
                .store(in: &cancellables)
        }

        private func setupUI() {
            titleLabel.text = String(localized: "Voice Dictation")
            titleLabel.font = .preferredFont(forTextStyle: .title2).bold
            titleLabel.textColor = .label
            titleLabel.textAlignment = .center

            subtitleLabel.text = String(localized: "Speak now. When finished, switch back to your previous app to insert the result.")
            subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
            subtitleLabel.textColor = .secondaryLabel
            subtitleLabel.textAlignment = .center
            subtitleLabel.numberOfLines = 0

            transcriptView.isEditable = false
            transcriptView.font = .preferredFont(forTextStyle: .body)
            transcriptView.textColor = .label
            transcriptView.backgroundColor = .secondarySystemBackground
            transcriptView.layer.cornerRadius = 14
            transcriptView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

            spinner.color = .accent
            spinner.hidesWhenStopped = true

            statusLabel.font = .preferredFont(forTextStyle: .footnote)
            statusLabel.textColor = .secondaryLabel
            statusLabel.textAlignment = .center
            statusLabel.numberOfLines = 0

            let statusRow = UIStackView(arrangedSubviews: [spinner, statusLabel])
            statusRow.axis = .horizontal
            statusRow.alignment = .center
            statusRow.spacing = 8

            var primaryConfig = UIButton.Configuration.filled()
            primaryConfig.baseBackgroundColor = .accent
            primaryConfig.baseForegroundColor = .white
            primaryConfig.cornerStyle = .large
            primaryConfig.title = String(localized: "Stop and Save")
            actionButton.configuration = primaryConfig
            actionButton.addTarget(self, action: #selector(handlePrimaryAction), for: .touchUpInside)

            closeButton.setTitle(String(localized: "Close"), for: .normal)
            closeButton.setTitleColor(.secondaryLabel, for: .normal)
            closeButton.addTarget(self, action: #selector(handleClose), for: .touchUpInside)

            [titleLabel, subtitleLabel, transcriptView, statusRow, actionButton, closeButton].forEach(view.addSubview)

            titleLabel.snp.makeConstraints { make in
                make.top.equalTo(view.safeAreaLayoutGuide).offset(24)
                make.leading.trailing.equalToSuperview().inset(20)
            }
            subtitleLabel.snp.makeConstraints { make in
                make.top.equalTo(titleLabel.snp.bottom).offset(8)
                make.leading.trailing.equalToSuperview().inset(20)
            }
            transcriptView.snp.makeConstraints { make in
                make.top.equalTo(subtitleLabel.snp.bottom).offset(20)
                make.leading.trailing.equalToSuperview().inset(20)
                make.height.greaterThanOrEqualTo(150)
            }
            statusRow.snp.makeConstraints { make in
                make.top.equalTo(transcriptView.snp.bottom).offset(12)
                make.centerX.equalToSuperview()
                make.leading.greaterThanOrEqualToSuperview().inset(20)
                make.trailing.lessThanOrEqualToSuperview().inset(20)
            }
            actionButton.snp.makeConstraints { make in
                make.top.greaterThanOrEqualTo(statusRow.snp.bottom).offset(16)
                make.leading.trailing.equalToSuperview().inset(20)
                make.height.equalTo(48)
            }
            closeButton.snp.makeConstraints { make in
                make.top.equalTo(actionButton.snp.bottom).offset(8)
                make.centerX.equalToSuperview()
                make.bottom.equalTo(view.safeAreaLayoutGuide).inset(16)
                make.height.equalTo(40)
            }
        }

        private func enter(_ phase: Phase, status: String, button title: String? = nil) {
            self.phase = phase
            isModalInPresentation = phase == .recording || phase == .transcribing
            if phase == .transcribing { spinner.startAnimating() } else { spinner.stopAnimating() }
            transcriptView.text = phase == .recording ? String(localized: "Listening...") : nil
            statusLabel.text = status
            if let title { actionButton.configuration?.title = title }
            actionButton.isEnabled = phase != .transcribing
        }

        private func startRecording() {
            enter(.recording, status: String(localized: "Recording..."), button: String(localized: "Stop and Save"))

            startTask = Task { @MainActor [weak self] in
                let granted = await AVAudioApplication.requestRecordPermission()
                guard let self, !Task.isCancelled, isControllerActive else { return }
                guard granted else {
                    return enter(.finished, status: String(localized: "Microphone is not authorized."), button: String(localized: "Done"))
                }
                do {
                    try startRecorder()
                } catch {
                    stopRecorder()
                    enter(.finished, status: error.localizedDescription, button: String(localized: "Done"))
                }
            }
        }

        private func startRecorder() throws {
            guard let url = recoveryStore.recordingURL else { throw CocoaError(.fileNoSuchFile) }
            recoveryStore.clear()
            try AppGroup.ensureDirectoryExcludedFromBackup(url.deletingLastPathComponent())
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            didActivateAudioSession = true
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(KeyboardWAVRecorder.sampleRate),
                AVNumberOfChannelsKey: Int(KeyboardWAVRecorder.channelCount),
                AVLinearPCMBitDepthKey: Int(KeyboardWAVRecorder.bitsPerSample),
            ])
            recorder.delegate = self
            self.recorder = recorder
            guard recorder.record(forDuration: KeyboardWAVRecorder.maxDurationSeconds) else { throw CocoaError(.fileWriteUnknown) }
        }

        /// The five minutes are over, or the file can no longer be written.
        nonisolated func audioRecorderDidFinishRecording(_: AVAudioRecorder, successfully _: Bool) {
            Task { @MainActor [weak self] in self?.finishRecording() }
        }

        nonisolated func audioRecorderEncodeErrorDidOccur(_: AVAudioRecorder, error _: Error?) {
            Task { @MainActor [weak self] in self?.finishRecording() }
        }

        @objc private func handlePrimaryAction() {
            switch phase {
            case .recording: finishRecording()
            case .kept: transcribe()
            case .transcribing: break
            case .preparing, .finished: handleClose()
            }
        }

        /// Whatever ends the recording first is the only one that gets through.
        private func finishRecording() {
            guard phase == .recording, recorder != nil else { return }
            stopRecorder()
            transcribe()
        }

        /// FlowDown cannot record in the background, and the file is only complete once the recorder has stopped.
        private func keepRecording() {
            guard phase == .recording, recorder != nil else { return }
            stopRecorder()
            guard case .recording = recoveryStore.loadPending() else { return finishWithoutSpeech() }
            enter(.kept, status: String(localized: "Your last recording is not transcribed yet. Tap to continue."), button: String(localized: "Continue"))
        }

        private func finishWithoutSpeech() {
            enter(.finished, status: String(localized: "No speech detected."), button: String(localized: "Done"))
        }

        private func transcribe() {
            guard case let .recording(url) = recoveryStore.loadPending() else { return finishWithoutSpeech() }
            enter(.transcribing, status: String(localized: "Processing speech..."))

            finishTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let choice = KeyboardServiceSelection.transcription(among: KeyboardSubscriptionScanner.scanAccounts().accounts)
                let result = await withBackgroundTime { [transcriber] in await transcriber.transcribe(url, with: choice) }
                guard !Task.isCancelled, isControllerActive else { return }
                guard recoveryStore.isPending(recordingID) else { return close(animated: false) }
                switch result {
                case let .success(text):
                    recoveryStore.clear()
                    recoveryStore.saveTranscript(text)
                    UIPasteboard.general.string = text
                    enter(
                        .finished,
                        status: String(localized: "Saved and copied. Switch back to your app and tap the microphone on the keyboard to insert it."),
                        button: String(localized: "Done"),
                    )
                    transcriptView.text = text
                case .failure(.nothingHeard):
                    recoveryStore.clear()
                    finishWithoutSpeech()
                case let .failure(failure):
                    let provider: SubscriptionProvider? = if case let .account(account) = choice {
                        SubscriptionProvider(rawValue: account.provider.rawValue)
                    } else {
                        nil
                    }
                    enter(.kept, status: Self.message(for: failure, from: provider), button: String(localized: "Retry"))
                }
            }
        }

        /// The keyboard's own words ask the person to open FlowDown, which is where this page is.
        static func message(for failure: KeyboardServiceFailure, from provider: SubscriptionProvider?) -> String {
            switch failure {
            case .signInExpired:
                provider.map { SubscriptionError.signInExpired($0).localizedDescription } ?? String(localized: "Sign in again to continue.")
            case .usageLimit:
                provider.map { SubscriptionError.usageLimitReached($0).localizedDescription } ?? String(localized: "Usage limit reached")
            case .refused: String(localized: "ChatGPT refused the request. Switch to System Voice in Settings.")
            case .speechNotAllowed: String(localized: "Speech recognizer is not authorized.")
            case .offline: String(localized: "No network. Tap to try again.")
            case .nothingHeard: String(localized: "No speech detected.")
            case .timedOut, .failed: String(localized: "Transcription failed. Tap to try again.")
            }
        }

        /// Back from the other app, where the keyboard may have inserted the text already.
        private func closeIfTranscribedElsewhere() {
            guard phase == .kept, !recoveryStore.isPending(recordingID) else { return }
            close(animated: false)
        }

        @objc private func handleClose() {
            close(animated: true)
        }

        private func close(animated: Bool) {
            teardownOnClose()
            dismiss(animated: animated)
        }

        private func stopRecorder() {
            recorder?.stop()
            recorder = nil
            recordingID = recoveryStore.recordingID
            if didActivateAudioSession {
                didActivateAudioSession = false
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
#endif
