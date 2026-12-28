import AlertController
import AVFAudio
import Speech
import UIKit

class SimpleSpeechController: AlertBaseController {
    var callback: (String) -> Void = { _ in }
    var onErrorCallback: (Error) -> Void = { _ in }

    private let divider = UIView()
    private let doneButton = UIButton()
    private let textView = UITextView()
    private let placeholderText = "..."
    private let transcriber = SystemSpeechTranscriber()
    private var audioEngine: AVAudioEngine?
    private var latestTranscript = ""
    private var isStopping = false
    private var hasStartedSession = false
    private var didActivateAudioSession = false
    private var startTask: Task<Void, Never>?

    override init() {
        super.init()
        overrideUserInterfaceStyle = .dark
    }

    deinit {
        startTask?.cancel()
    }

    override func contentViewDidLoad() {
        super.contentViewDidLoad()
        contentView.snp.makeConstraints { $0.size.equalTo(CGSize(width: 300, height: 200)) }
        divider.backgroundColor = .white.withAlphaComponent(0.1)
        doneButton.isEnabled = false
        doneButton.setTitle(NSLocalizedString("Preparing Transcript...", comment: ""), for: .normal)
        doneButton.setTitleColor(.white, for: .normal)
        doneButton.setTitleColor(.white.withAlphaComponent(0.25), for: .disabled)
        doneButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        doneButton.addTarget(self, action: #selector(stopTranscriptButton), for: .touchUpInside)

        textView.isEditable = false
        textView.isSelectable = false
        textView.text = placeholderText
        textView.textColor = .label
        textView.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .title3).pointSize, weight: .semibold)
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.showsVerticalScrollIndicator = false
        textView.showsHorizontalScrollIndicator = false
        [divider, doneButton, textView].forEach(contentView.addSubview)
    }

    override func dimmingViewTapped() {
        super.dimmingViewTapped()
        stopTranscriptButton()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStartedSession, !isStopping else { return }
        hasStartedSession = true
        startTask = Task { @MainActor [weak self] in
            await self?.startTranscript()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed else { return }
        startTask?.cancel()
        startTask = nil
        if !isStopping {
            isStopping = true
            stopAudioEngine()
            Task { await transcriber.cancel() }
        }
    }

    override func contentViewLayout(in bounds: CGRect) {
        super.contentViewLayout(in: bounds)
        doneButton.frame = CGRect(x: 0, y: bounds.height - 50, width: bounds.width, height: 50)
        divider.frame = CGRect(x: 0, y: bounds.height - 50, width: bounds.width, height: 1)
        textView.frame = CGRect(x: 10, y: 10, width: bounds.width - 20, height: divider.frame.minY - 20)
    }

    @objc private func stopTranscriptButton() {
        guard !isStopping else { return }
        isStopping = true
        startTask?.cancel()
        startTask = nil
        doneButton.isEnabled = false
        doneButton.setTitle(NSLocalizedString("Transcript Stopped", comment: ""), for: .normal)
        stopAudioEngine()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalized = await self.transcriber.finish()
            let fallbackText: String
            if !self.latestTranscript.isEmpty {
                fallbackText = self.latestTranscript
            } else {
                let currentText = self.textView.text ?? ""
                fallbackText = currentText == self.placeholderText ? "" : currentText
            }
            let text = finalized.isEmpty ? fallbackText : finalized
            self.callback(text)
            self.dismiss(animated: true)
        }
    }

    private func startTranscript() async {
        do {
            guard try await startTranscriptSession() else { return }
            guard !Task.isCancelled, !isStopping, presentingViewController != nil, !isBeingDismissed else {
                await transcriber.cancel()
                stopAudioEngine()
                return
            }
            doneButton.doWithAnimation { self.doneButton.isEnabled = true }
            doneButton.setTitle(NSLocalizedString("Stop Transcript", comment: ""), for: .normal)
        } catch is CancellationError {
            stopAudioEngine()
            await transcriber.cancel()
        } catch {
            stopAudioEngine()
            await transcriber.cancel()
            guard !isStopping else { return }
            isStopping = true
            onErrorCallback(error)
            if presentingViewController != nil, !isBeingDismissed {
                dismiss(animated: true)
            }
        }
    }

    private func stopAudioEngine() {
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

    private func speechError(_ message: String) -> NSError {
        NSError(domain: "SpeechRecognizer", code: 0, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func startTranscriptSession() async throws -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw speechError(NSLocalizedString("Microphone is not authorized.", comment: ""))
        }
        guard !Task.isCancelled, !isStopping, presentingViewController != nil, !isBeingDismissed else { return false }

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        didActivateAudioSession = true

        let locale = SystemSpeechTranscriber.preferredSpeechLocale()
        try await transcriber.start(locale: locale) { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopping else { return }
                let text = update.fullText
                guard !text.isEmpty else { return }
                self.latestTranscript = text
                self.textView.text = text
                self.textView.doWithAnimation {
                    self.textView.contentOffset = CGPoint(x: 0, y: max(0, self.textView.contentSize.height - self.textView.bounds.height))
                }
            }
        }

        guard !Task.isCancelled, !isStopping, presentingViewController != nil, !isBeingDismissed else {
            await transcriber.cancel()
            stopAudioEngine()
            return false
        }

        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            await transcriber.cancel()
            stopAudioEngine()
            throw SystemSpeechError.recognizerUnavailable
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.transcriber.appendAudioBuffer(buffer)
        }
        audioEngine = engine
        engine.prepare()
        try engine.start()
        return true
    }
}
