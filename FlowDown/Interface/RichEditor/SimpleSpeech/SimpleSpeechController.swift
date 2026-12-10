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
    private var audioEngine: AVAudioEngine?
    private var recognitionTask: SFSpeechRecognitionTask?

    override init() {
        super.init()
        overrideUserInterfaceStyle = .dark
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
        Task { @MainActor in await startTranscript() }
    }

    override func contentViewLayout(in bounds: CGRect) {
        super.contentViewLayout(in: bounds)
        doneButton.frame = CGRect(x: 0, y: bounds.height - 50, width: bounds.width, height: 50)
        divider.frame = CGRect(x: 0, y: bounds.height - 50, width: bounds.width, height: 1)
        textView.frame = CGRect(x: 10, y: 10, width: bounds.width - 20, height: divider.frame.minY - 20)
    }

    @objc private func stopTranscriptButton() {
        doneButton.isEnabled = false
        doneButton.setTitle(NSLocalizedString("Transcript Stopped", comment: ""), for: .normal)
        stopTranscript()
        var text = textView.text ?? ""
        if text.hasSuffix(placeholderText) { text.removeLast(placeholderText.count) }
        callback(text)
        dismiss(animated: true)
    }

    private func startTranscript() async {
        do {
            guard try await startTranscriptSession() else { return }
            doneButton.doWithAnimation { self.doneButton.isEnabled = true }
            doneButton.setTitle(NSLocalizedString("Stop Transcript", comment: ""), for: .normal)
        } catch {
            onErrorCallback(error)
            stopTranscript()
            dismiss(animated: true)
        }
    }

    private func stopTranscript() {
        recognitionTask?.cancel()
        recognitionTask = nil
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func speechError(_ message: String) -> NSError {
        NSError(domain: "SpeechRecognizer", code: 0, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func startTranscriptSession() async throws -> Bool {
        let speechStatus: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
        }
        guard speechStatus == .authorized else { throw speechError(NSLocalizedString("Speech recognizer is not authorized.", comment: "")) }
        guard await AVAudioApplication.requestRecordPermission() else { throw speechError(NSLocalizedString("Microphone is not authorized.", comment: "")) }
        guard presentingViewController != nil, !isBeingDismissed else { return false }

        let appLang = Bundle.main.preferredLocalizations.first ?? "en"
        let preferred = appLang != "en" ? appLang : (Locale.preferredLanguages.first ?? "en")
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: preferred.replacingOccurrences(of: "_", with: "-"))) else {
            throw speechError(NSLocalizedString("Speech recognizer is not available.", comment: ""))
        }
        recognitionTask = recognizer.recognitionTask(with: request) { result, _ in
            guard let result else { return }
            self.textView.text = result.bestTranscription.formattedString
            self.textView.doWithAnimation {
                self.textView.contentOffset = CGPoint(x: 0, y: max(0, self.textView.contentSize.height - self.textView.bounds.height))
            }
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: engine.inputNode.outputFormat(forBus: 0)) { buffer, _ in request.append(buffer) }
        engine.prepare()
        try engine.start()
        audioEngine = engine
        return true
    }
}
