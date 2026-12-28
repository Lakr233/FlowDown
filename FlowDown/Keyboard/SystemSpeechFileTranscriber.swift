import AVFAudio
import Foundation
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
    /// 0 to 1, the average over all characters.
    private(set) var confidence: Double = 0
    private var weight = 0

    mutating func addConfidence(_ value: Double, characters: Int) {
        guard characters > 0 else { return }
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

protocol KeyboardSystemTranscribing: Sendable {
    func prepare(_ locales: [Locale]) async
    func transcribe(_ recording: URL, in locales: [Locale]) async -> Result<String, KeyboardServiceFailure>
}

/// System Voice of the keyboard: hears the finished recording once per language and keeps the surer result. All
/// languages go through the same recognizer, because the confidence of different ones does not compare.
struct SystemSpeechFileTranscriber: KeyboardSystemTranscribing {
    static let timeoutSeconds: TimeInterval = 45

    /// Asks the system to download the languages it does not have yet.
    func prepare(_ locales: [Locale]) async {
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }
        for locale in locales {
            for recognizer in ModernSpeechFileRecognizer.Kind.allCases {
                guard let module = await recognizer.module(for: locale) else { continue }
                if await AssetInventory.status(forModules: [module.speechModule]) != .installed {
                    try? await AssetInventory.assetInstallationRequest(supporting: [module.speechModule])?.downloadAndInstall()
                }
                break
            }
        }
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
        var heard: [SpokenText] = []
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            for kind in ModernSpeechFileRecognizer.Kind.allCases where heard.isEmpty {
                heard = await ModernSpeechFileRecognizer.recognize(recording, in: locales, with: kind) ?? []
            }
        }
        if heard.isEmpty {
            guard await isLegacyAuthorized() else { return .failure(.failed) }
            for locale in locales {
                if let text = await LegacySpeechFileRecognizer.recognize(recording, in: locale) { heard.append(text) }
            }
        }
        guard !heard.isEmpty, !Task.isCancelled else { return .failure(.failed) }
        guard let best = SpokenText.best(of: heard) else { return .failure(.nothingHeard) }
        return .success(best.text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func isLegacyAuthorized() async -> Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else {
            return SFSpeechRecognizer.authorizationStatus() == .authorized
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable in continuation.resume(returning: $0 == .authorized) }
        }
    }
}

// MARK: - iOS 26 and later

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
            func add(_ text: AttributedString) {
                spoken.text += String(text.characters)
                for run in text.runs {
                    spoken.addConfidence(run.transcriptionConfidence ?? 0, characters: text[run.range].characters.count)
                }
            }
            switch self {
            case let .speech(module):
                for try await result in module.results where result.isFinal { add(result.text) }
            case let .dictation(module):
                for try await result in module.results where result.isFinal { add(result.text) }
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

    /// `nil` unless every language is installed and works.
    static func recognize(_ recording: URL, in locales: [Locale], with kind: Kind) async -> [SpokenText]? {
        var modules: [Module] = []
        for locale in locales {
            guard let module = await kind.module(for: locale),
                  await AssetInventory.status(forModules: [module.speechModule]) == .installed
            else { return nil }
            modules.append(module)
        }
        var heard: [SpokenText] = []
        for module in modules {
            guard let text = try? await recognize(recording, with: module) else { return nil }
            heard.append(text)
        }
        return heard
    }

    private static func recognize(_ recording: URL, with module: Module) async throws -> SpokenText {
        let file = try AVAudioFile(forReading: recording, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module.speechModule], considering: file.processingFormat)
            ?? file.processingFormat
        let analyzer = SpeechAnalyzer(modules: [module.speechModule])
        let results = Task { try await module.collect() }
        do {
            let reader = SpeechFileReader(file: file, format: format)
            let end = try await analyzer.analyzeSequence(AsyncStream { reader.next().map { AnalyzerInput(buffer: $0) } })
            if let end { try await analyzer.finalizeAndFinish(through: end) } else { await analyzer.cancelAndFinishNow() }
            return try await results.value
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

/// Hands out a recording a second at a time in the format the recognizer wants.
private final class SpeechFileReader: @unchecked Sendable {
    private let file: AVAudioFile
    private let format: AVAudioFormat
    private let converter: AVAudioConverter?

    init(file: AVAudioFile, format: AVAudioFormat) {
        self.file = file
        self.format = format
        converter = file.processingFormat == format ? nil : AVAudioConverter(from: file.processingFormat, to: format)
    }

    func next() -> AVAudioPCMBuffer? {
        let source = file.processingFormat
        guard file.framePosition < file.length,
              let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(source.sampleRate)),
              (try? file.read(into: buffer)) != nil, buffer.frameLength > 0
        else { return nil }
        guard let converter else { return buffer }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / source.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var isSupplied = false
        let status = converter.convert(to: output, error: nil) { _, status in
            status.pointee = isSupplied ? .noDataNow : .haveData
            defer { isSupplied = true }
            return isSupplied ? nil : buffer
        }
        return status == .error ? nil : output
    }
}

// MARK: - Earlier systems, and languages that are not installed

private enum LegacySpeechFileRecognizer {
    private final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var task: SFSpeechRecognitionTask?
        private var continuation: CheckedContinuation<SpokenText?, Never>?
        private var transcript = LegacySpeechTranscript()
        private var spoken = SpokenText()

        func run(_ request: SFSpeechURLRecognitionRequest, with recognizer: SFSpeechRecognizer) async -> SpokenText? {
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
            guard let result else {
                guard let error = error as NSError? else { return }
                let isSilence = error.domain == "kAFAssistantErrorDomain" && error.code == 1110
                return finish(isUsable: isSilence || lock.withLock { !transcript.fullText.isEmpty })
            }
            let isOver = lock.withLock {
                // After a pause the recognizer starts over; only the end of each part has confidence values.
                let isPartEnd = result.speechRecognitionMetadata != nil || result.isFinal
                transcript.receive(result.bestTranscription.formattedString, endsSegment: result.speechRecognitionMetadata != nil, isFinal: result.isFinal)
                if isPartEnd {
                    for segment in result.bestTranscription.segments where segment.confidence > 0 {
                        spoken.addConfidence(Double(segment.confidence), characters: segment.substring.count)
                    }
                }
                return result.isFinal
            }
            if isOver { finish(isUsable: true) }
        }

        private func cancel() {
            lock.withLock { task }?.cancel()
            finish(isUsable: false)
        }

        private func finish(isUsable: Bool) {
            let (continuation, spoken) = lock.withLock {
                defer { self.continuation = nil }
                self.spoken.text = transcript.fullText
                return (self.continuation, self.spoken)
            }
            continuation?.resume(returning: isUsable ? spoken : nil)
        }
    }

    static func recognize(_ recording: URL, in locale: Locale) async -> SpokenText? {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: recording)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        return await Session().run(request, with: recognizer)
    }
}
