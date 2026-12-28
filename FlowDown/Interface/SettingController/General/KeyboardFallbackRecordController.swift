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
        private var wavRecorder: KeyboardWAVRecorder?
        private var latestText = ""
        private var isRecording = false

        private let titleLabel = UILabel()
        private let subtitleLabel = UILabel()
        private let transcriptView = UITextView()
        private let statusLabel = UILabel()
        private let spinner = UIActivityIndicatorView(style: .medium)
        private let actionButton = UIButton(type: .system)
        private let closeButton = UIButton(type: .system)

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            view.tintColor = .accent

            setupUI()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            startRecording()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stopAudioEngineOnly()
            if isRecording {
                isRecording = false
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
            guard !isRecording else { return }
            isRecording = true
            latestText = ""
            statusLabel.text = String(localized: "Recording...")

            Task { @MainActor [weak self] in
                guard let self else { return }
                guard await AVAudioApplication.requestRecordPermission() else {
                    self.isRecording = false
                    self.statusLabel.text = String(localized: "Microphone is not authorized.")
                    self.actionButton.isEnabled = false
                    return
                }
                do {
                    let audioSession = AVAudioSession.sharedInstance()
                    try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
                    try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

                    try await self.transcriber.start(locale: SystemSpeechTranscriber.preferredSpeechLocale()) { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.latestText = update.fullText
                            self.transcriptView.text = update.fullText.isEmpty ? String(localized: "Listening...") : update.fullText
                        }
                    }

                    let engine = AVAudioEngine()
                    let inputFormat = engine.inputNode.outputFormat(forBus: 0)
                    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                        self?.transcriber.appendAudioBuffer(buffer)
                    }
                    engine.prepare()
                    try engine.start()
                    self.audioEngine = engine
                } catch {
                    self.isRecording = false
                    self.stopAudioEngineOnly()
                    self.statusLabel.text = error.localizedDescription
                }
            }
        }

        @objc private func handlePrimaryAction() {
            guard isRecording else {
                dismiss(animated: true)
                return
            }
            isRecording = false
            actionButton.isEnabled = false
            stopAudioEngineOnly()
            spinner.startAnimating()
            statusLabel.text = String(localized: "Processing speech...")

            Task { @MainActor [weak self] in
                guard let self else { return }
                let finalized = await self.transcriber.finish().trimmingCharacters(in: .whitespacesAndNewlines)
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
                    switch outcome {
                    case let .polished(polished):
                        outputText = polished
                    case let .fallbackToRaw(text, _):
                        outputText = text
                    }
                }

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
            dismiss(animated: true)
        }

        private func stopAudioEngineOnly() {
            if let engine = audioEngine {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                audioEngine = nil
            }
            wavRecorder?.close()
            wavRecorder = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
#endif
