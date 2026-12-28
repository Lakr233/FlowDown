#if !targetEnvironment(macCatalyst)
    import AVFAudio
    import SnapKit
    import UIKit

    /// Main-app fallback voice recording sheet launched strictly when the user explicitly taps
    /// "Record in FlowDown" (`flowdown://keyboard/record`) inside the keyboard's fallback card.
    /// Captures via `AVAudioEngine` + `SystemSpeechTranscriber`, optionally polishes with the
    /// chosen subscription, saves the transcript to the shared App Group, and copies it to clipboard.
    final class KeyboardFallbackRecordController: UIViewController {
        private let transcriber = SystemSpeechTranscriber()
        private let polishService = KeyboardPolishService()
        private let recoveryStore = KeyboardRecoveryStore()

        private var audioEngine: AVAudioEngine?
        private var latestText = ""
        private var isRecording = false
        private var hasStartedRecording = false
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
            let wasRecording = isRecording
            isRecording = false
            stopAudioEngineOnly()
            if wasRecording || hasStartedRecording {
                Task { await transcriber.cancel() }
            }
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
            latestText = ""
            statusLabel.text = String(localized: "Recording...")

            startTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = await AVAudioApplication.requestRecordPermission()
                guard !Task.isCancelled, self.isRecording, self.isControllerActive else {
                    self.isRecording = false
                    return
                }
                guard granted else {
                    self.isRecording = false
                    self.statusLabel.text = String(localized: "Microphone is not authorized.")
                    self.actionButton.isEnabled = false
                    return
                }
                do {
                    let audioSession = AVAudioSession.sharedInstance()
                    try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
                    try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
                    self.didActivateAudioSession = true

                    try await self.transcriber.start(locale: SystemSpeechTranscriber.preferredSpeechLocale()) { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self, self.isRecording, self.isControllerActive else { return }
                            self.latestText = update.fullText
                            self.transcriptView.text = update.fullText.isEmpty ? String(localized: "Listening...") : update.fullText
                        }
                    }

                    guard !Task.isCancelled, self.isRecording, self.isControllerActive else {
                        self.isRecording = false
                        self.stopAudioEngineOnly()
                        await self.transcriber.cancel()
                        return
                    }

                    let engine = AVAudioEngine()
                    let inputFormat = engine.inputNode.outputFormat(forBus: 0)
                    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                        self.isRecording = false
                        self.stopAudioEngineOnly()
                        await self.transcriber.cancel()
                        throw SystemSpeechError.recognizerUnavailable
                    }
                    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                        self?.transcriber.appendAudioBuffer(buffer)
                    }
                    self.audioEngine = engine
                    engine.prepare()
                    try engine.start()
                } catch is CancellationError {
                    self.isRecording = false
                    self.stopAudioEngineOnly()
                    await self.transcriber.cancel()
                } catch {
                    self.isRecording = false
                    self.stopAudioEngineOnly()
                    await self.transcriber.cancel()
                    if self.isControllerActive {
                        self.statusLabel.text = error.localizedDescription
                    }
                }
            }
        }

        @objc private func handlePrimaryAction() {
            guard isRecording else {
                teardownOnClose()
                dismiss(animated: true)
                return
            }
            isRecording = false
            startTask?.cancel()
            startTask = nil
            actionButton.isEnabled = false
            stopAudioEngineOnly()
            spinner.startAnimating()
            statusLabel.text = String(localized: "Processing speech...")

            finishTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let finalized = await self.transcriber.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !Task.isCancelled, self.isControllerActive else { return }
                let rawText = finalized.isEmpty ? self.latestText.trimmingCharacters(in: .whitespacesAndNewlines) : finalized

                var outputText = rawText
                let scan = KeyboardSubscriptionScanner.scanAccounts()
                let selected = KeyboardSubscriptionScanner.resolveSelectedOption(
                    selectedAccountID: KeyboardPreferences.selectedAccountID(),
                    in: scan,
                )
                if case let .subscription(account) = selected, !rawText.isEmpty {
                    let outcome = await self.polishService.polish(
                        rawTranscript: rawText,
                        wavAudioData: nil,
                        audioDurationSeconds: 0,
                        account: account,
                    )
                    guard !Task.isCancelled, self.isControllerActive else { return }
                    switch outcome {
                    case let .polished(polished):
                        outputText = polished
                    case let .fallbackToRaw(text, _):
                        outputText = text
                    }
                }

                guard !Task.isCancelled, self.isControllerActive else { return }
                self.spinner.stopAnimating()
                if !outputText.isEmpty {
                    self.recoveryStore.saveFallbackTranscript(outputText)
                    UIPasteboard.general.string = outputText
                    self.transcriptView.text = outputText
                    self.statusLabel.text = String(localized: "Saved and copied. Switch back to your app and tap Insert on the keyboard.")
                } else {
                    self.statusLabel.text = String(localized: "No speech detected.")
                }
                var doneConfig = self.actionButton.configuration
                doneConfig?.title = String(localized: "Done")
                self.actionButton.configuration = doneConfig
                self.actionButton.isEnabled = true
            }
        }

        @objc private func handleClose() {
            teardownOnClose()
            dismiss(animated: true)
        }

        private func stopAudioEngineOnly() {
            if let engine = audioEngine {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                audioEngine = nil
            }
            if didActivateAudioSession {
                didActivateAudioSession = false
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
#endif
