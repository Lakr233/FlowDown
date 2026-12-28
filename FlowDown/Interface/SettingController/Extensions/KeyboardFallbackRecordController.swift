#if !targetEnvironment(macCatalyst)
    import AVFAudio
    import SnapKit
    import UIKit

    /// Records in FlowDown when the keyboard cannot, opened from the keyboard with `flowdown://keyboard/record`. The text
    /// goes to the clipboard and waits in the App Group for the keyboard, which inserts it.
    final class KeyboardFallbackRecordController: UIViewController {
        private let transcriber = KeyboardRecordingTranscriber()
        private let recoveryStore = KeyboardRecoveryStore()

        private var recorder: AVAudioRecorder?
        private var isRecording = false
        private var hasStartedRecording = false
        /// The recording is still there after its transcription failed.
        private var canRetry = false
        private var isClosed = false
        private var didActivateAudioSession = false
        private var startTask: Task<Void, Never>?
        private var finishTask: Task<Void, Never>?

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
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !hasStartedRecording, !isClosed else { return }
            hasStartedRecording = true
            startRecording()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard isBeingDismissed || isMovingFromParent else { return }
            teardownOnClose()
        }

        private func teardownOnClose() {
            isClosed = true
            startTask?.cancel()
            startTask = nil
            finishTask?.cancel()
            finishTask = nil
            isRecording = false
            stopRecorder()
            if !canRetry, case .recording = recoveryStore.loadPending() { recoveryStore.clear() }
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
            transcriptView.text = String(localized: "Listening...")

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

        private func startRecording() {
            guard !isRecording, !isClosed else { return }
            isRecording = true
            statusLabel.text = String(localized: "Recording...")

            startTask = Task { @MainActor [weak self] in
                let granted = await AVAudioApplication.requestRecordPermission()
                guard let self, !Task.isCancelled, isRecording, isControllerActive else { return }
                guard granted else {
                    isRecording = false
                    statusLabel.text = String(localized: "Microphone is not authorized.")
                    actionButton.isEnabled = false
                    return
                }
                do {
                    try startRecorder()
                } catch {
                    isRecording = false
                    stopRecorder()
                    statusLabel.text = error.localizedDescription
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
            self.recorder = recorder
            guard recorder.record(forDuration: KeyboardWAVRecorder.maxDurationSeconds) else { throw CocoaError(.fileWriteUnknown) }
        }

        @objc private func handlePrimaryAction() {
            guard isRecording || canRetry else {
                teardownOnClose()
                dismiss(animated: true)
                return
            }
            isRecording = false
            canRetry = false
            startTask?.cancel()
            startTask = nil
            actionButton.isEnabled = false
            stopRecorder()
            spinner.startAnimating()
            statusLabel.text = String(localized: "Processing speech...")

            finishTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let result: Result<String, KeyboardServiceFailure> = if case let .recording(url) = recoveryStore.loadPending() {
                    await transcriber.transcribe(url, with: KeyboardServiceSelection.transcription(among: KeyboardSubscriptionScanner.scanAccounts().accounts))
                } else {
                    .failure(.nothingHeard)
                }
                guard !Task.isCancelled, isControllerActive else { return }
                spinner.stopAnimating()
                switch result {
                case let .success(text):
                    recoveryStore.clear()
                    recoveryStore.saveTranscript(text)
                    UIPasteboard.general.string = text
                    transcriptView.text = text
                    statusLabel.text = String(localized: "Saved and copied. Switch back to your app and tap the microphone on the keyboard to insert it.")
                case .failure(.nothingHeard):
                    recoveryStore.clear()
                    statusLabel.text = String(localized: "No speech detected.")
                case let .failure(failure):
                    canRetry = true
                    statusLabel.text = KeyboardViewSnapshot(state: .retry(failure)).caption
                }
                var configuration = actionButton.configuration
                configuration?.title = canRetry ? String(localized: "Retry") : String(localized: "Done")
                actionButton.configuration = configuration
                actionButton.isEnabled = true
            }
        }

        @objc private func handleClose() {
            teardownOnClose()
            dismiss(animated: true)
        }

        private func stopRecorder() {
            recorder?.stop()
            recorder = nil
            if didActivateAudioSession {
                didActivateAudioSession = false
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
#endif
