import AVFAudio
import Foundation
import Network
import Speech
import UIKit

/// Which languages System Voice listens in: at most two, because every language is one more pass over the recording.
enum SystemSpeechLanguages {
    static let limit = 2

    @MainActor
    static var candidates: [Locale] {
        candidates(keyboardLanguages: UITextInputMode.activeInputModes.compactMap(\.primaryLanguage))
    }

    /// The first system language, then the languages the person also has a keyboard for. A person whose system is in
    /// English and who types in Chinese speaks either.
    static func candidates(
        preferredLanguages: [String] = Locale.preferredLanguages,
        keyboardLanguages: [String],
        supportedLocales: Set<Locale>? = nil,
    ) -> [Locale] {
        // "emoji" is the emoji keyboard and "mul" is this one.
        let keyboards = keyboardLanguages.filter { $0 != "emoji" && $0 != "mul" }
        let keyboardCodes = Set(keyboards.compactMap(languageCode))
        let alsoTyped = preferredLanguages.dropFirst().filter { languageCode($0).map(keyboardCodes.contains) ?? false }
        var codes: Set<String> = []
        var locales: [Locale] = []
        for identifier in preferredLanguages.prefix(1) + alsoTyped + keyboards + preferredLanguages.dropFirst() {
            guard locales.count < limit, let code = languageCode(identifier), !codes.contains(code),
                  let locale = SystemSpeechTranscriber.resolveSpeechLocale(for: identifier, supportedLocales: supportedLocales)
            else { continue }
            codes.insert(code)
            locales.append(locale)
        }
        return locales.isEmpty ? [SystemSpeechTranscriber.preferredSpeechLocale()] : locales
    }

    private static func languageCode(_ identifier: String) -> String? {
        Locale.Language(identifier: identifier).languageCode?.identifier
    }
}

struct SpokenText: Equatable, Sendable {
    var text = ""
    /// 0 to 1, the average over all characters that have one. Spaces and punctuation may have none.
    private(set) var confidence: Double = 0
    private var weight = 0

    mutating func addConfidence(_ value: Double?, characters: Int) {
        guard let value, characters > 0 else { return }
        confidence = (confidence * Double(weight) + value * Double(characters)) / Double(weight + characters)
        weight += characters
    }

    /// The same recording heard in several languages: the one the recognizer is surest about.
    static func best(of candidates: [SpokenText]) -> SpokenText? {
        candidates
            .filter { $0.text.contains { $0.isLetter || $0.isNumber } }
            .reduce(nil) { best, next in
                guard let best, best.confidence >= next.confidence else { return next }
                return best
            }
    }
}

/// What came of listening in one language.
enum SpeechOutcome: Equatable, Sendable {
    /// Heard to the end. The text is empty when nobody spoke.
    case heard(SpokenText)
    /// There is no recognizer for this language.
    case unavailable
    case failed(KeyboardServiceFailure)

    /// "No speech detected" is a normal end. After any other error the rest of the recording was not heard.
    init(_ spoken: SpokenText, endedBy error: NSError?) {
        let isNormalEnd = error.map { $0.domain == "kAFAssistantErrorDomain" && $0.code == 1110 } ?? true
        self = isNormalEnd ? .heard(spoken) : .failed(.failed)
    }
}

protocol KeyboardSystemTranscribing: Sendable {
    func prepare(_ locales: [Locale]) async
    func transcribe(_ recording: URL, in locales: [Locale]) async -> Result<String, KeyboardServiceFailure>
    /// Whether one of them is not heard only because nobody was asked about speech recognition yet.
    func leavesOutLanguage(of locales: [Locale]) async -> Bool
}

/// System Voice of the keyboard: hears the finished recording once per language and keeps the surer result.
struct SystemSpeechFileTranscriber: KeyboardSystemTranscribing {
    static let timeoutSeconds: TimeInterval = 45

    /// Asks the system to download the languages it does not have yet.
    func prepare(_ locales: [Locale]) async {
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }
        let modules = await ModernSpeechFileRecognizer.modules(for: locales)
        for module in locales.compactMap({ modules[$0] }) {
            try? await AssetInventory.assetInstallationRequest(supporting: [module.speechModule])?.downloadAndInstall()
        }
    }

    /// Whether a language is not installed, so that hearing all of them takes the speech recognition permission.
    static func needsPermission(for locales: [Locale]) async -> Bool {
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return true }
        return await ModernSpeechFileRecognizer.modules(for: locales, installedOnly: true).count < locales.count
    }

    func leavesOutLanguage(of locales: [Locale]) async -> Bool {
        await Self.leavesOutLanguage(SFSpeechRecognizer.authorizationStatus()) { await Self.needsPermission(for: locales) }
    }

    static func leavesOutLanguage(_ status: SFSpeechRecognizerAuthorizationStatus, needsPermission: () async -> Bool) async -> Bool {
        guard status == .notDetermined else { return false }
        return await needsPermission()
    }

    func transcribe(_ recording: URL, in locales: [Locale]) async -> Result<String, KeyboardServiceFailure> {
        await withTaskGroup(of: Result<String, KeyboardServiceFailure>.self) { group in
            group.addTask { await Self.recognize(recording, in: locales) }
            group.addTask {
                try? await Task.sleep(for: .seconds(Self.timeoutSeconds))
                return .failure(.timedOut)
            }
            let first = await group.next() ?? .failure(.failed)
            group.cancelAll()
            return first
        }
    }

    private static func recognize(_ recording: URL, in locales: [Locale]) async -> Result<String, KeyboardServiceFailure> {
        var installed: [Locale] = []
        var onDevice: (Locale) async -> SpeechOutcome = { _ in .unavailable }
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            let modules = await ModernSpeechFileRecognizer.modules(for: locales, installedOnly: true)
            installed = locales.filter { modules[$0] != nil }
            onDevice = { locale in
                guard let module = modules[locale] else { return .unavailable }
                let spoken = try? await ModernSpeechFileRecognizer.recognize(recording, with: module)
                return spoken.map(SpeechOutcome.heard) ?? .failed(.failed)
            }
        }
        return await hear(
            locales,
            installed: installed,
            isAllowed: await isLegacyAllowed(asking: installed.count < locales.count),
            onDevice: onDevice,
            legacy: { await LegacySpeechFileRecognizer.recognize(recording, in: $0) },
        )
    }

    /// All languages go through the same recognizer, because the confidence of different ones does not compare. If one is
    /// not installed or fails on the device, the earlier recognizer hears them all. Where that is not allowed, the
    /// installed languages have to do.
    static func hear(
        _ locales: [Locale],
        installed: [Locale],
        isAllowed: Bool,
        onDevice: (Locale) async -> SpeechOutcome,
        legacy: (Locale) async -> SpeechOutcome,
    ) async -> Result<String, KeyboardServiceFailure> {
        if installed.count == locales.count || !isAllowed {
            guard !installed.isEmpty else { return .failure(.speechNotAllowed) }
            let result = await surest(of: installed, heardBy: onDevice)
            // The person may have spoken the language that is missing.
            if installed.count < locales.count, result == .failure(.nothingHeard) { return .failure(.speechNotAllowed) }
            guard isAllowed, case let .failure(failure) = result, failure != .nothingHeard else { return result }
        }
        return await surest(of: locales, heardBy: legacy)
    }

    /// A language without a recognizer is left out. One that failed may be the one that was spoken, so then there is no
    /// result and the recording stays.
    private static func surest(
        of locales: [Locale],
        heardBy recognizer: (Locale) async -> SpeechOutcome,
    ) async -> Result<String, KeyboardServiceFailure> {
        var heard: [SpokenText] = []
        for locale in locales {
            switch await recognizer(locale) {
            case let .heard(spoken): heard.append(spoken)
            case .unavailable: continue
            case let .failed(failure): return .failure(failure)
            }
        }
        guard !heard.isEmpty else { return .failure(.failed) }
        guard let best = SpokenText.best(of: heard) else { return .failure(.nothingHeard) }
        return .success(best.text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Only FlowDown can ask. A keyboard cannot show the question.
    private static func isLegacyAllowed(asking: Bool) async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard asking, status == .notDetermined, Bundle.main.bundleURL.pathExtension != "appex" else { return status == .authorized }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable in continuation.resume(returning: $0 == .authorized) }
        }
    }
}

// MARK: - iOS 26 and later

@available(iOS 26.0, macCatalyst 26.0, *)
extension SpokenText {
    mutating func add(_ recognized: AttributedString) {
        text += String(recognized.characters)
        for run in recognized.runs {
            addConfidence(run.transcriptionConfidence, characters: recognized[run.range].characters.count)
        }
    }
}

@available(iOS 26.0, macCatalyst 26.0, *)
enum ModernSpeechFileRecognizer {
    enum Module: Sendable {
        case speech(SpeechTranscriber)
        case dictation(DictationTranscriber)

        var speechModule: any SpeechModule {
            switch self {
            case let .speech(module): module
            case let .dictation(module): module
            }
        }

        func collect() async throws -> SpokenText {
            var spoken = SpokenText()
            switch self {
            case let .speech(module):
                for try await result in module.results where result.isFinal { spoken.add(result.text) }
            case let .dictation(module):
                for try await result in module.results where result.isFinal { spoken.add(result.text) }
            }
            return spoken
        }
    }

    enum Kind: CaseIterable, Sendable {
        case speech
        case dictation

        func module(for locale: Locale) async -> Module? {
            switch self {
            case .speech:
                guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
                return .speech(SpeechTranscriber(
                    locale: locale,
                    transcriptionOptions: [],
                    reportingOptions: [],
                    attributeOptions: [.transcriptionConfidence],
                ))
            case .dictation:
                guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
                return .dictation(DictationTranscriber(
                    locale: locale,
                    contentHints: [],
                    transcriptionOptions: [.punctuation],
                    reportingOptions: [],
                    attributeOptions: [.transcriptionConfidence],
                ))
            }
        }
    }

    /// One kind for all languages: the first that supports the most of them, or has the most of them installed. Both are
    /// the same once `prepare` has downloaded everything.
    static func modules(for locales: [Locale], installedOnly: Bool = false) async -> [Locale: Module] {
        var best: [Locale: Module] = [:]
        for kind in Kind.allCases {
            var modules: [Locale: Module] = [:]
            for locale in locales {
                guard let module = await kind.module(for: locale) else { continue }
                if installedOnly, await AssetInventory.status(forModules: [module.speechModule]) != .installed { continue }
                modules[locale] = module
            }
            if modules.count > best.count { best = modules }
        }
        return best
    }

    static func recognize(_ recording: URL, with module: Module) async throws -> SpokenText {
        let file = try AVAudioFile(forReading: recording, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module.speechModule], considering: file.processingFormat)
            ?? file.processingFormat
        let analyzer = SpeechAnalyzer(modules: [module.speechModule])
        let results = Task { try await module.collect() }
        do {
            let reader = SpeechFileReader(file: file, format: format)
            let end = try await analyzer.analyzeSequence(AsyncStream { reader.next().map { AnalyzerInput(buffer: $0) } })
            guard reader.isAtEnd else { throw CocoaError(.fileReadCorruptFile) }
            if let end { try await analyzer.finalizeAndFinish(through: end) } else { await analyzer.cancelAndFinishNow() }
            return try await results.value
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

/// Hands out a recording a second at a time in the format the recognizer wants. Stops early when it cannot be read.
final class SpeechFileReader: @unchecked Sendable {
    private let file: AVAudioFile
    private let format: AVAudioFormat
    private let converter: AVAudioConverter?
    private var hasFailed = false

    var isAtEnd: Bool { !hasFailed && file.framePosition >= file.length }

    init(file: AVAudioFile, format: AVAudioFormat) {
        self.file = file
        self.format = format
        converter = file.processingFormat == format ? nil : AVAudioConverter(from: file.processingFormat, to: format)
    }

    func next() -> AVAudioPCMBuffer? {
        let source = file.processingFormat
        guard file.framePosition < file.length else { return nil }
        hasFailed = true
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(source.sampleRate)),
              (try? file.read(into: buffer)) != nil, buffer.frameLength > 0
        else { return nil }
        guard let converter else {
            hasFailed = false
            return buffer
        }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / source.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var isSupplied = false
        let status = converter.convert(to: output, error: nil) { _, status in
            status.pointee = isSupplied ? .noDataNow : .haveData
            defer { isSupplied = true }
            return isSupplied ? nil : buffer
        }
        hasFailed = status == .error
        return hasFailed ? nil : output
    }
}

// MARK: - Earlier systems, and languages that are not installed

private enum LegacySpeechFileRecognizer {
    private final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var task: SFSpeechRecognitionTask?
        private var continuation: CheckedContinuation<SpeechOutcome, Never>?
        private var transcript = LegacySpeechTranscript()
        private var spoken = SpokenText()

        func run(_ request: SFSpeechURLRecognitionRequest, with recognizer: SFSpeechRecognizer) async -> SpeechOutcome {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.withLock { self.continuation = continuation }
                    let task = recognizer.recognitionTask(with: request) { [self] result, error in receive(result, error: error) }
                    lock.withLock { self.task = task }
                    if Task.isCancelled { cancel() }
                }
            } onCancel: { cancel() }
        }

        private func receive(_ result: SFSpeechRecognitionResult?, error: Error?) {
            if let result {
                lock.withLock {
                    // After a pause the recognizer starts over; only the end of each part has confidence values.
                    let isPartEnd = result.speechRecognitionMetadata != nil || result.isFinal
                    transcript.receive(result.bestTranscription.formattedString, endsSegment: result.speechRecognitionMetadata != nil, isFinal: result.isFinal)
                    if isPartEnd {
                        for segment in result.bestTranscription.segments where segment.confidence > 0 {
                            spoken.addConfidence(Double(segment.confidence), characters: segment.substring.count)
                        }
                    }
                }
            }
            if error != nil || result?.isFinal == true { finish(error: error as NSError?) }
        }

        private func cancel() {
            lock.withLock { task }?.cancel()
            finish(error: CancellationError() as NSError)
        }

        private func finish(error: NSError?) {
            let (continuation, spoken) = lock.withLock {
                defer { self.continuation = nil }
                self.spoken.text = transcript.fullText
                return (self.continuation, self.spoken)
            }
            continuation?.resume(returning: SpeechOutcome(spoken, endedBy: error))
        }
    }

    static func recognize(_ recording: URL, in locale: Locale) async -> SpeechOutcome {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return .unavailable }
        if !recognizer.supportsOnDeviceRecognition, await isOffline() { return .failed(.offline) }
        guard recognizer.isAvailable else { return .failed(.failed) }
        let request = SFSpeechURLRecognitionRequest(url: recording)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        return await Session().run(request, with: recognizer)
    }

    private static func isOffline() async -> Bool {
        for await path in NWPathMonitor() { return path.status == .unsatisfied }
        return false
    }
}
