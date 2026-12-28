import AVFAudio
import Foundation
import os
#if canImport(Speech)
    import Speech
#endif

struct SpeechTranscriptUpdate: Equatable, Sendable {
    let stableText: String
    let volatileText: String

    var fullText: String {
        stableText + volatileText
    }
}

enum SystemSpeechError: Error, LocalizedError {
    case recognizerUnavailable
    case speechNotAuthorized

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable:
            String(localized: "Speech recognizer is not available.")
        case .speechNotAuthorized:
            String(localized: "Speech recognizer is not authorized.")
        }
    }
}

protocol KeyboardSpeechTranscribing: AnyObject, Sendable {
    func start(locale: Locale, onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void) async throws
    func appendPCM16(_ data: Data, sampleRate: Double)
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer)
    func finish() async -> String
    func cancel() async
}

/// Unified system on-device speech recognizer shared between `FlowDownKeyboard` and the main app's
/// `SimpleSpeechController`. Prefers iOS 26+ `SpeechAnalyzer` (`SpeechTranscriber` with automatic
/// `DictationTranscriber` fallback for unsupported locales) and falls back cleanly to `SFSpeechRecognizer`
/// on iOS 17 to 25 or when modern speech assets are not installed.
final class SystemSpeechTranscriber: KeyboardSpeechTranscribing, @unchecked Sendable {
    enum BackendKind: Equatable, Sendable {
        case speechAnalyzer
        case dictationAnalyzer
        case sfSpeechRecognizer
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private var activeBackend: (any InternalSpeechBackend)?

    private struct State {
        var latestUpdate = SpeechTranscriptUpdate(stableText: "", volatileText: "")
        var activeKind: BackendKind?
    }

    var activeBackendKind: BackendKind? {
        stateLock.withLock { $0.activeKind }
    }

    static func preferredSpeechLocale(bundle: Bundle = .main, preferredLanguages: [String] = Locale.preferredLanguages) -> Locale {
        let appLang = bundle.preferredLocalizations.first ?? "en"
        let identifier = appLang != "en" ? appLang : (preferredLanguages.first ?? "en")
        return Locale(identifier: identifier.replacingOccurrences(of: "_", with: "-"))
    }

    func start(
        locale: Locale = SystemSpeechTranscriber.preferredSpeechLocale(),
        onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void,
    ) async throws {
        await cancel()
        stateLock.withLock {
            $0.latestUpdate = SpeechTranscriptUpdate(stableText: "", volatileText: "")
            $0.activeKind = nil
        }

        let wrappedUpdate: @Sendable (SpeechTranscriptUpdate) -> Void = { [weak self] update in
            self?.stateLock.withLock { $0.latestUpdate = update }
            onUpdate(update)
        }

        #if canImport(Speech)
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                if let modern = await ModernSpeechAnalyzerBackend.makeIfAvailable(locale: locale) {
                    do {
                        try await modern.start(onUpdate: wrappedUpdate)
                        activeBackend = modern
                        stateLock.withLock { $0.activeKind = modern.kind }
                        return
                    } catch {
                        await modern.cancel()
                    }
                }
            }
        #endif

        let legacy = LegacySFSpeechBackend(locale: locale)
        try await legacy.start(onUpdate: wrappedUpdate)
        activeBackend = legacy
        stateLock.withLock { $0.activeKind = .sfSpeechRecognizer }
    }

    func appendPCM16(_ data: Data, sampleRate: Double = 16_000) {
        guard let buffer = Self.pcmBuffer(fromInt16PCM: data, sampleRate: sampleRate) else { return }
        activeBackend?.append(buffer: buffer)
    }

    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        activeBackend?.append(buffer: buffer)
    }

    func finish() async -> String {
        let backend = activeBackend
        activeBackend = nil
        if let backend {
            let finalText = await backend.finish()
            if !finalText.isEmpty {
                return finalText
            }
        }
        return stateLock.withLock { $0.latestUpdate.fullText }
    }

    func cancel() async {
        let backend = activeBackend
        activeBackend = nil
        await backend?.cancel()
    }

    static func pcmBuffer(fromInt16PCM data: Data, sampleRate: Double) -> AVAudioPCMBuffer? {
        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatInt16,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: true,
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.int16ChannelData
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            memcpy(channelData[0], src, frameCount * MemoryLayout<Int16>.size)
        }
        return buffer
    }
}

private protocol InternalSpeechBackend: AnyObject, Sendable {
    var kind: SystemSpeechTranscriber.BackendKind { get }
    func start(onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void) async throws
    func append(buffer: AVAudioPCMBuffer)
    func finish() async -> String
    func cancel() async
}

// MARK: - iOS 26+ SpeechAnalyzer Backend

#if canImport(Speech)
    @available(iOS 26.0, macCatalyst 26.0, *)
    private final class ModernSpeechAnalyzerBackend: InternalSpeechBackend, @unchecked Sendable {
        enum ModuleBox: @unchecked Sendable {
            case speech(SpeechTranscriber)
            case dictation(DictationTranscriber)

            var asSpeechModule: any SpeechModule {
                switch self {
                case let .speech(t): t
                case let .dictation(d): d
                }
            }
        }

        let kind: SystemSpeechTranscriber.BackendKind
        private let moduleBox: ModuleBox
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var analyzer: SpeechAnalyzer?
            var targetFormat: AVAudioFormat?
            var converter: AVAudioConverter?
            var converterSourceFormat: AVAudioFormat?
            var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
            var resultsTask: Task<Void, Never>?
            var finalizedText: String = ""
            var volatileText: String = ""
        }

        private init(kind: SystemSpeechTranscriber.BackendKind, moduleBox: ModuleBox) {
            self.kind = kind
            self.moduleBox = moduleBox
        }

        static func makeIfAvailable(locale: Locale) async -> ModernSpeechAnalyzerBackend? {
            if SpeechTranscriber.isAvailable,
               let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            {
                let transcriber = SpeechTranscriber(
                    locale: resolved,
                    transcriptionOptions: [],
                    reportingOptions: [.volatileResults, .fastResults],
                    attributeOptions: [],
                )
                let status = await AssetInventory.status(forModules: [transcriber])
                if status == .installed {
                    return ModernSpeechAnalyzerBackend(kind: .speechAnalyzer, moduleBox: .speech(transcriber))
                }
            }

            if let dictLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
                let dictation = DictationTranscriber(
                    locale: dictLocale,
                    contentHints: [.shortForm],
                    transcriptionOptions: [.punctuation],
                    reportingOptions: [.volatileResults, .frequentFinalization],
                    attributeOptions: [],
                )
                let status = await AssetInventory.status(forModules: [dictation])
                if status == .installed {
                    return ModernSpeechAnalyzerBackend(kind: .dictationAnalyzer, moduleBox: .dictation(dictation))
                }
            }

            return nil
        }

        func start(onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void) async throws {
            let module = moduleBox.asSpeechModule
            let preferredInput = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)
            let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: preferredInput)
                ?? preferredInput

            let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
            let analyzer = SpeechAnalyzer(modules: [module], options: options)
            try await analyzer.prepareToAnalyze(in: targetFormat)

            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(64))

            let resultsTask = Task { [weak self] in
                guard let self else { return }
                switch self.moduleBox {
                case let .speech(transcriber):
                    do {
                        for try await result in transcriber.results {
                            self.handleSegment(text: String(result.text.characters), isFinal: result.isFinal, onUpdate: onUpdate)
                        }
                    } catch {
                        // Stream ended or cancelled.
                    }
                case let .dictation(dictation):
                    do {
                        for try await result in dictation.results {
                            self.handleSegment(text: String(result.text.characters), isFinal: result.isFinal, onUpdate: onUpdate)
                        }
                    } catch {
                        // Stream ended or cancelled.
                    }
                }
            }

            lock.withLock {
                $0.analyzer = analyzer
                $0.targetFormat = targetFormat
                $0.inputContinuation = continuation
                $0.resultsTask = resultsTask
            }

            try await analyzer.start(inputSequence: stream)
        }

        private func handleSegment(text: String, isFinal: Bool, onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void) {
            let update: SpeechTranscriptUpdate = lock.withLock { state in
                if isFinal {
                    state.finalizedText += text
                    state.volatileText = ""
                } else {
                    state.volatileText = text
                }
                return SpeechTranscriptUpdate(stableText: state.finalizedText, volatileText: state.volatileText)
            }
            onUpdate(update)
        }

        func append(buffer: AVAudioPCMBuffer) {
            let converted: AVAudioPCMBuffer? = lock.withLock { state in
                guard state.inputContinuation != nil else { return nil }
                guard let targetFormat = state.targetFormat else { return buffer }
                if buffer.format == targetFormat {
                    return buffer
                }
                if state.converter == nil || state.converterSourceFormat != buffer.format {
                    state.converter = AVAudioConverter(from: buffer.format, to: targetFormat)
                    state.converterSourceFormat = buffer.format
                }
                guard let converter = state.converter else { return buffer }
                return Self.convert(buffer: buffer, using: converter, to: targetFormat)
            }
            guard let converted else { return }
            let continuation = lock.withLock { $0.inputContinuation }
            continuation?.yield(AnalyzerInput(buffer: converted))
        }

        func finish() async -> String {
            let (analyzer, continuation, resultsTask) = lock.withLock { state -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) in
                let triple = (state.analyzer, state.inputContinuation, state.resultsTask)
                state.inputContinuation = nil
                return triple
            }
            continuation?.finish()
            if let analyzer {
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
            }
            if let resultsTask {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await resultsTask.value }
                    group.addTask { try? await Task.sleep(for: .milliseconds(350)) }
                    _ = await group.next()
                    group.cancelAll()
                }
                resultsTask.cancel()
            }
            return lock.withLock { state in
                let full = state.finalizedText + state.volatileText
                state.analyzer = nil
                state.resultsTask = nil
                return full
            }
        }

        func cancel() async {
            let (analyzer, continuation, resultsTask) = lock.withLock { state -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) in
                let triple = (state.analyzer, state.inputContinuation, state.resultsTask)
                state.analyzer = nil
                state.inputContinuation = nil
                state.resultsTask = nil
                return triple
            }
            continuation?.finish()
            resultsTask?.cancel()
            if let analyzer {
                await analyzer.cancelAndFinishNow()
            }
        }

        private static func convert(
            buffer: AVAudioPCMBuffer,
            using converter: AVAudioConverter,
            to targetFormat: AVAudioFormat,
        ) -> AVAudioPCMBuffer? {
            let ratio = targetFormat.sampleRate / max(1, buffer.format.sampleRate)
            let capacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32)
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, error == nil, output.frameLength > 0 else { return nil }
            return output
        }
    }
#endif

// MARK: - iOS 17–25 & Fallback SFSpeechRecognizer Backend

private final class LegacySFSpeechBackend: InternalSpeechBackend, @unchecked Sendable {
    let kind: SystemSpeechTranscriber.BackendKind = .sfSpeechRecognizer
    private let locale: Locale
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        var latestText: String = ""
        var finalContinuation: CheckedContinuation<String, Never>?
    }

    init(locale: Locale) {
        self.locale = locale
    }

    func start(onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void) async throws {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable authStatus in
                continuation.resume(returning: authStatus)
            }
        }
        guard status == .authorized else {
            throw SystemSpeechError.speechNotAuthorized
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer() else {
            throw SystemSpeechError.recognizerUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                let continuationToResume: CheckedContinuation<String, Never>? = self.lock.withLock { state in
                    state.latestText = text
                    if isFinal {
                        let cont = state.finalContinuation
                        state.finalContinuation = nil
                        return cont
                    }
                    return nil
                }
                onUpdate(SpeechTranscriptUpdate(
                    stableText: isFinal ? text : "",
                    volatileText: isFinal ? "" : text,
                ))
                continuationToResume?.resume(returning: text)
            } else if error != nil {
                let (text, cont) = self.lock.withLock { state -> (String, CheckedContinuation<String, Never>?) in
                    let pending = state.finalContinuation
                    state.finalContinuation = nil
                    return (state.latestText, pending)
                }
                cont?.resume(returning: text)
            }
        }

        lock.withLock {
            $0.request = request
            $0.task = task
            $0.latestText = ""
        }
    }

    func append(buffer: AVAudioPCMBuffer) {
        let request = lock.withLock { $0.request }
        request?.append(buffer)
    }

    func finish() async -> String {
        let request = lock.withLock { $0.request }
        request?.endAudio()

        let text = await withTaskGroup(of: String.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let immediate: String? = self.lock.withLock { state in
                        guard state.task != nil else { return state.latestText }
                        state.finalContinuation = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(450))
                return self.lock.withLock { state in
                    let cont = state.finalContinuation
                    state.finalContinuation = nil
                    cont?.resume(returning: state.latestText)
                    return state.latestText
                }
            }
            let first = await group.next() ?? ""
            group.cancelAll()
            return first
        }

        lock.withLock { state in
            state.task?.finish()
            state.task = nil
            state.request = nil
        }
        return text
    }

    func cancel() async {
        let (task, request, cont, latest) = lock.withLock { state -> (SFSpeechRecognitionTask?, SFSpeechAudioBufferRecognitionRequest?, CheckedContinuation<String, Never>?, String) in
            let tuple = (state.task, state.request, state.finalContinuation, state.latestText)
            state.task = nil
            state.request = nil
            state.finalContinuation = nil
            return tuple
        }
        request?.endAudio()
        task?.cancel()
        cont?.resume(returning: latest)
    }
}
