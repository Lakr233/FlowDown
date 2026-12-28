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
    /// Audio stays on this device whenever the recognizer can work here. Where it cannot, Apple's servers may be used.
    nonisolated static func makeLegacyRequest(supportsOnDeviceRecognition: Bool) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = supportsOnDeviceRecognition
        return request
    }

    enum BackendKind: Equatable, Sendable {
        case speechAnalyzer
        case dictationAnalyzer
        case sfSpeechRecognizer
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var latestUpdate = SpeechTranscriptUpdate(stableText: "", volatileText: "")
        var activeKind: BackendKind?
        var activeBackend: (any InternalSpeechBackend)?
        var generation: UInt64 = 0
    }

    deinit {
        let backend = stateLock.withLock { state -> (any InternalSpeechBackend)? in
            state.generation &+= 1
            let current = state.activeBackend
            state.activeBackend = nil
            state.activeKind = nil
            return current
        }
        if let backend {
            backend.cancelSynchronously()
            Task {
                await backend.cancel()
            }
        }
    }

    var activeBackendKind: BackendKind? {
        stateLock.withLock { $0.activeKind }
    }

    private static let canonicalLanguageDefaults: [String: String] = [
        "en": "en-US",
        "ja": "ja-JP",
        "ko": "ko-KR",
        "de": "de-DE",
        "fr": "fr-FR",
        "es": "es-ES",
        "pt": "pt-BR",
        "it": "it-IT",
        "ru": "ru-RU",
        "ar": "ar-SA",
        "nl": "nl-NL",
        "sv": "sv-SE",
        "da": "da-DK",
        "nb": "nb-NO",
        "fi": "fi-FI",
        "pl": "pl-PL",
        "tr": "tr-TR",
        "th": "th-TH",
        "vi": "vi-VN",
        "id": "id-ID",
        "ms": "ms-MY",
        "hi": "hi-IN",
        "he": "he-IL",
        "uk": "uk-UA",
        "cs": "cs-CZ",
        "el": "el-GR",
        "hu": "hu-HU",
        "ro": "ro-RO",
        "sk": "sk-SK",
        "ca": "ca-ES",
        "hr": "hr-HR",
    ]

    static func preferredSpeechLocale(
        bundle: Bundle = .main,
        preferredLanguages: [String] = Locale.preferredLanguages,
        currentLocale: Locale = .current,
        supportedLocales: Set<Locale>? = nil,
    ) -> Locale {
        let supported: Set<Locale>
        if let supportedLocales {
            supported = supportedLocales
        } else {
            #if canImport(Speech)
                supported = SFSpeechRecognizer.supportedLocales()
            #else
                supported = []
            #endif
        }

        // 1. Check full BCP-47 tags from `Locale.preferredLanguages` first.
        for language in preferredLanguages {
            if let resolved = resolveSpeechLocale(
                for: language,
                currentLocale: currentLocale,
                supportedLocales: supported,
            ) {
                return resolved
            }
        }

        // 2. Fall back to the bundle's preferred localizations (e.g. when preferredLanguages is empty or unsupported).
        for localization in bundle.preferredLocalizations {
            if let resolved = resolveSpeechLocale(
                for: localization,
                currentLocale: currentLocale,
                supportedLocales: supported,
            ) {
                return resolved
            }
        }

        // 3. Fall back to current locale, then canonical en-US.
        if let resolved = resolveSpeechLocale(
            for: currentLocale.identifier,
            currentLocale: currentLocale,
            supportedLocales: supported,
        ) {
            return resolved
        }
        return resolveSpeechLocale(for: "en-US", currentLocale: currentLocale, supportedLocales: supported)
            ?? Locale(identifier: "en-US")
    }

    /// Maps regionless or script-only BCP-47 tags (notably `"zh-Hans"` and `"zh-Hant"`) to valid regional
    /// speech recognition locales and validates against `supportedLocales` when non-empty.
    static func resolveSpeechLocale(
        for rawIdentifier: String,
        currentLocale: Locale = .current,
        supportedLocales: Set<Locale>? = nil,
    ) -> Locale? {
        let trimmed = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-")

        let supported: Set<Locale>
        if let supportedLocales {
            supported = supportedLocales
        } else {
            #if canImport(Speech)
                supported = SFSpeechRecognizer.supportedLocales()
            #else
                supported = []
            #endif
        }

        let components = Locale.Components(identifier: normalized)
        let language = components.languageComponents.languageCode?.identifier.lowercased()
            ?? normalized.split(separator: "-").first.map { String($0).lowercased() }
        guard let language, !language.isEmpty else { return nil }
        let script = components.languageComponents.script?.identifier
        let region = components.languageComponents.region?.identifier.uppercased()
        let currentRegion = currentLocale.region?.identifier.uppercased()

        var candidates: [String] = []
        if language == "zh" {
            if script == "Hans" {
                let effectiveRegion = region ?? currentRegion
                if effectiveRegion == "SG" {
                    candidates.append("zh-SG")
                }
                candidates.append("zh-CN")
            } else if script == "Hant" {
                let effectiveRegion = region ?? currentRegion
                if effectiveRegion == "HK" || effectiveRegion == "MO" {
                    candidates.append("zh-HK")
                    candidates.append("zh-TW")
                } else {
                    candidates.append("zh-TW")
                    candidates.append("zh-HK")
                }
            } else if let region {
                candidates.append("zh-\(region)")
                if region == "MO" {
                    candidates.append("zh-HK")
                }
                if region != "CN" {
                    candidates.append("zh-CN")
                }
            } else {
                if currentRegion == "TW" {
                    candidates.append(contentsOf: ["zh-TW", "zh-CN"])
                } else if currentRegion == "HK" || currentRegion == "MO" {
                    candidates.append(contentsOf: ["zh-HK", "zh-TW", "zh-CN"])
                } else if currentRegion == "SG" {
                    candidates.append(contentsOf: ["zh-SG", "zh-CN"])
                } else {
                    candidates.append(contentsOf: ["zh-CN", "zh-TW"])
                }
            }
        } else if language == "yue" {
            candidates.append(contentsOf: ["yue-CN", "zh-HK"])
        } else {
            if let region {
                candidates.append("\(language)-\(region)")
            } else if let currentRegion {
                candidates.append("\(language)-\(currentRegion)")
            }
            if let canonical = canonicalLanguageDefaults[language], !candidates.contains(canonical) {
                candidates.append(canonical)
            }
            if !candidates.contains(normalized) {
                candidates.append(normalized)
            }
        }

        guard !supported.isEmpty else {
            return Locale(identifier: candidates.first ?? normalized)
        }

        let supportedByNormalizedTag: [String: Locale] = Dictionary(
            supported.map { ($0.identifier.replacingOccurrences(of: "_", with: "-").lowercased(), $0) },
            uniquingKeysWith: { first, _ in first },
        )

        for candidate in candidates {
            if let matched = supportedByNormalizedTag[candidate.lowercased()] {
                return Locale(identifier: matched.identifier.replacingOccurrences(of: "_", with: "-"))
            }
        }

        // For non-Chinese languages, fall back to any supported locale sharing the same base language.
        if language != "zh" {
            let matchingLanguage = supported
                .filter { locale in
                    let comp = Locale.Components(identifier: locale.identifier.replacingOccurrences(of: "_", with: "-"))
                    return comp.languageComponents.languageCode?.identifier.lowercased() == language
                }
                .sorted { $0.identifier < $1.identifier }
            if let first = matchingLanguage.first {
                return Locale(identifier: first.identifier.replacingOccurrences(of: "_", with: "-"))
            }
        }

        return nil
    }

    func start(
        locale: Locale = SystemSpeechTranscriber.preferredSpeechLocale(),
        onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void,
    ) async throws {
        let (sessionGeneration, previousBackend) = stateLock.withLock { state -> (UInt64, (any InternalSpeechBackend)?) in
            state.generation &+= 1
            let previous = state.activeBackend
            state.activeBackend = nil
            state.activeKind = nil
            state.latestUpdate = SpeechTranscriptUpdate(stableText: "", volatileText: "")
            return (state.generation, previous)
        }
        await previousBackend?.cancel()
        try Task.checkCancellation()
        guard stateLock.withLock({ $0.generation == sessionGeneration }) else {
            throw CancellationError()
        }

        let wrappedUpdate: @Sendable (SpeechTranscriptUpdate) -> Void = { [weak self] update in
            guard let self else { return }
            let isCurrent = self.stateLock.withLock { state -> Bool in
                guard state.generation == sessionGeneration else { return false }
                state.latestUpdate = update
                return true
            }
            guard isCurrent else { return }
            onUpdate(update)
        }

        #if canImport(Speech)
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                if let modern = await ModernSpeechAnalyzerBackend.makeIfAvailable(locale: locale) {
                    if Task.isCancelled || stateLock.withLock({ $0.generation != sessionGeneration }) {
                        await modern.cancel()
                        throw CancellationError()
                    }
                    do {
                        try await modern.start(onUpdate: wrappedUpdate)
                        let installed = stateLock.withLock { state -> Bool in
                            guard !Task.isCancelled, state.generation == sessionGeneration else { return false }
                            state.activeBackend = modern
                            state.activeKind = modern.kind
                            return true
                        }
                        if installed {
                            return
                        } else {
                            await modern.cancel()
                            throw CancellationError()
                        }
                    } catch is CancellationError {
                        await modern.cancel()
                        throw CancellationError()
                    } catch {
                        await modern.cancel()
                        if Task.isCancelled || stateLock.withLock({ $0.generation != sessionGeneration }) {
                            throw CancellationError()
                        }
                    }
                }
                if Task.isCancelled || stateLock.withLock({ $0.generation != sessionGeneration }) {
                    throw CancellationError()
                }
            }
        #endif

        let legacy = LegacySFSpeechBackend(locale: locale)
        do {
            try await legacy.start(onUpdate: wrappedUpdate)
        } catch {
            await legacy.cancel()
            throw error
        }
        let installed = stateLock.withLock { state -> Bool in
            guard !Task.isCancelled, state.generation == sessionGeneration else { return false }
            state.activeBackend = legacy
            state.activeKind = .sfSpeechRecognizer
            return true
        }
        if !installed {
            await legacy.cancel()
            throw CancellationError()
        }
    }

    func appendPCM16(_ data: Data, sampleRate: Double = 16_000) {
        let backend = stateLock.withLock { $0.activeBackend }
        guard let backend, let buffer = Self.pcmBuffer(fromInt16PCM: data, sampleRate: sampleRate) else { return }
        backend.append(buffer: buffer)
    }

    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        let backend = stateLock.withLock { $0.activeBackend }
        backend?.append(buffer: buffer)
    }

    func finish() async -> String {
        let (backend, fallbackText) = stateLock.withLock { state -> ((any InternalSpeechBackend)?, String) in
            state.generation &+= 1
            let current = state.activeBackend
            state.activeBackend = nil
            state.activeKind = nil
            return (current, state.latestUpdate.fullText)
        }
        if let backend {
            let finalText = await backend.finish()
            if !finalText.isEmpty {
                return finalText
            }
        }
        let latest = stateLock.withLock { $0.latestUpdate.fullText }
        return latest.isEmpty ? fallbackText : latest
    }

    func cancel() async {
        let backend = stateLock.withLock { state -> (any InternalSpeechBackend)? in
            state.generation &+= 1
            let current = state.activeBackend
            state.activeBackend = nil
            state.activeKind = nil
            return current
        }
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
    func cancelSynchronously()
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

        deinit {
            cancelSynchronously()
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

            if let dictLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale),
               !(await DictationTranscriber.installedLocales).isEmpty
            {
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
            try Task.checkCancellation()

            let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
            let analyzer = SpeechAnalyzer(modules: [module], options: options)
            try await analyzer.prepareToAnalyze(in: targetFormat)
            if Task.isCancelled {
                await analyzer.cancelAndFinishNow()
                throw CancellationError()
            }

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

            do {
                try await analyzer.start(inputSequence: stream)
            } catch {
                await cancel()
                throw error
            }
            if Task.isCancelled {
                await cancel()
                throw CancellationError()
            }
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
            enum Action {
                case drop
                case passthrough(AsyncStream<AnalyzerInput>.Continuation)
                case convert(AVAudioFormat, AVAudioConverter?)
            }

            let action: Action = lock.withLock { state in
                guard let continuation = state.inputContinuation else { return .drop }
                guard let targetFormat = state.targetFormat else { return .passthrough(continuation) }
                if buffer.format == targetFormat {
                    return .passthrough(continuation)
                }
                if state.converterSourceFormat == buffer.format, let cached = state.converter {
                    // Check out cached converter so conversion runs completely outside the unfair lock.
                    state.converter = nil
                    return .convert(targetFormat, cached)
                }
                return .convert(targetFormat, nil)
            }

            switch action {
            case .drop:
                return
            case let .passthrough(continuation):
                continuation.yield(AnalyzerInput(buffer: buffer))
            case let .convert(targetFormat, cachedConverter):
                let converter: AVAudioConverter
                if let cachedConverter {
                    converter = cachedConverter
                } else {
                    guard let created = AVAudioConverter(from: buffer.format, to: targetFormat) else {
                        // Never feed an incompatible raw buffer into SpeechAnalyzer.
                        return
                    }
                    converter = created
                }

                let converted = Self.convert(buffer: buffer, using: converter, to: targetFormat)
                let continuation: AsyncStream<AnalyzerInput>.Continuation? = lock.withLock { state in
                    guard let continuation = state.inputContinuation else { return nil }
                    if state.targetFormat == targetFormat {
                        state.converter = converter
                        state.converterSourceFormat = buffer.format
                    }
                    return continuation
                }
                guard let converted, let continuation else { return }
                continuation.yield(AnalyzerInput(buffer: converted))
            }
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
                let drainTimeout = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    resultsTask.cancel()
                }
                await withTaskCancellationHandler {
                    await resultsTask.value
                } onCancel: {
                    drainTimeout.cancel()
                    resultsTask.cancel()
                }
                drainTimeout.cancel()
            }
            return lock.withLock { state in
                let full = state.finalizedText + state.volatileText
                state.analyzer = nil
                state.resultsTask = nil
                state.converter = nil
                state.converterSourceFormat = nil
                return full
            }
        }

        func cancelSynchronously() {
            let (continuation, resultsTask) = lock.withLock { state -> (AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) in
                let pair = (state.inputContinuation, state.resultsTask)
                state.inputContinuation = nil
                state.resultsTask = nil
                state.converter = nil
                state.converterSourceFormat = nil
                return pair
            }
            continuation?.finish()
            resultsTask?.cancel()
        }

        func cancel() async {
            let (analyzer, continuation, resultsTask) = lock.withLock { state -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) in
                let triple = (state.analyzer, state.inputContinuation, state.resultsTask)
                state.analyzer = nil
                state.inputContinuation = nil
                state.resultsTask = nil
                state.converter = nil
                state.converterSourceFormat = nil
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

// MARK: - Segments of the SFSpeechRecognizer Backend

/// Joins what `SFSpeechRecognizer` hears before and after a pause. On-device recognition starts over after a pause of
/// a second or two and leaves the earlier words out of its next results; recognition over the network repeats them.
struct LegacySpeechTranscript: Equatable, Sendable {
    private var segments: [String] = []
    private var current = ""
    /// The current segment did not start with the settled text, so it is not the whole text so far.
    private var isSeparateSegment = false

    var update: SpeechTranscriptUpdate {
        let settled = settledText
        return SpeechTranscriptUpdate(stableText: settled, volatileText: Self.separator(between: settled, and: current) + current)
    }

    var fullText: String { update.fullText }

    private var settledText: String { segments.reduce("") { $0 + Self.separator(between: $0, and: $1) + $1 } }

    mutating func receive(_ result: String, endsSegment: Bool, isFinal: Bool) {
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = Self.words(in: text)
        defer { if endsSegment || isFinal { settle() } }
        guard !words.isEmpty else { return }

        if let last = segments.last {
            let known = Self.words(in: settledText) + (isSeparateSegment ? Self.words(in: current) : [])
            if words.starts(with: known), !isSeparateSegment || !current.isEmpty {
                // The whole text so far.
                segments = []
                current = text
                isSeparateSegment = false
                return
            }
            if isFinal, current.isEmpty, words.starts(with: Self.words(in: last)) {
                // The segment that was just settled, again.
                segments[segments.count - 1] = text
                return
            }
            isSeparateSegment = true
        }
        if Self.startsOver(words, after: Self.words(in: current)) {
            settle()
            isSeparateSegment = true
        }
        current = text
    }

    private mutating func settle() {
        guard !current.isEmpty else { return }
        segments.append(current)
        current = ""
        isSeparateSegment = false
    }

    /// Whether `new` is another segment although the end of `old` was never announced: much shorter, with another
    /// beginning. A correction keeps about the same length, except numbers ("two thousand and six" to "2006").
    private static func startsOver(_ new: [String], after old: [String]) -> Bool {
        guard let first = new.first, let oldFirst = old.first, first != oldFirst else { return false }
        guard new.joined().count * 2 <= old.joined().count else { return false }
        let isNumber = first.allSatisfy(\.isNumber)
        return !(isNumber && old.suffix(new.count - 1) == new.dropFirst())
    }

    /// Lowercase and without punctuation. Chinese and Japanese have no spaces: each character counts as a word.
    private static func words(in text: String) -> [String] {
        var words: [String] = []
        var word = ""
        for character in text.lowercased() {
            let isWordCharacter = character.isLetter || character.isNumber
            if isWordCharacter, !isChineseOrJapanese(character) {
                word.append(character)
                continue
            }
            if !word.isEmpty { words.append(word) }
            word = ""
            if isWordCharacter { words.append(String(character)) }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

    private static func separator(between left: String, and right: String) -> String {
        guard let last = left.last, let first = right.first else { return "" }
        if last.isWhitespace || first.isWhitespace { return "" }
        return isChineseOrJapanese(last) && isChineseOrJapanese(first) ? "" : " "
    }

    /// Characters and punctuation.
    private static func isChineseOrJapanese(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return switch scalar {
        case 0x3000 ... 0x30FF, 0x31F0 ... 0x31FF, 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF, 0xFF00 ... 0xFF9F, 0x20000 ... 0x3FFFF: true
        default: false
        }
    }
}

// MARK: - iOS 17–25 & Fallback SFSpeechRecognizer Backend

private final class LegacySFSpeechBackend: InternalSpeechBackend, @unchecked Sendable {
    let kind: SystemSpeechTranscriber.BackendKind = .sfSpeechRecognizer
    private let locale: Locale
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        var transcript = LegacySpeechTranscript()
        var latestText: String { transcript.fullText }
        var isCompleted: Bool = false
        var finalContinuation: CheckedContinuation<String, Never>?
    }

    init(locale: Locale) {
        self.locale = locale
    }

    deinit {
        cancelSynchronously()
    }

    func start(onUpdate: @escaping @Sendable (SpeechTranscriptUpdate) -> Void) async throws {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable authStatus in
                continuation.resume(returning: authStatus)
            }
        }
        try Task.checkCancellation()
        guard status == .authorized else {
            throw SystemSpeechError.speechNotAuthorized
        }
        let resolvedLocale = SystemSpeechTranscriber.resolveSpeechLocale(for: locale.identifier) ?? locale
        guard let recognizer = SFSpeechRecognizer(locale: resolvedLocale)
            ?? SFSpeechRecognizer(locale: locale)
            ?? SFSpeechRecognizer()
        else {
            throw SystemSpeechError.recognizerUnavailable
        }

        let request = SystemSpeechTranscriber.makeLegacyRequest(supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition)

        lock.withLock {
            $0.request = request
            $0.task = nil
            $0.transcript = LegacySpeechTranscript()
            $0.isCompleted = false
        }

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                let endsSegment = result.speechRecognitionMetadata != nil
                let isFinal = result.isFinal
                let (update, continuationToResume) = self.lock.withLock { state -> (SpeechTranscriptUpdate, CheckedContinuation<String, Never>?) in
                    state.transcript.receive(text, endsSegment: endsSegment, isFinal: isFinal)
                    guard isFinal else { return (state.transcript.update, nil) }
                    state.isCompleted = true
                    let cont = state.finalContinuation
                    state.finalContinuation = nil
                    return (state.transcript.update, cont)
                }
                onUpdate(update)
                continuationToResume?.resume(returning: update.fullText)
            } else if error != nil {
                let (text, cont) = self.lock.withLock { state -> (String, CheckedContinuation<String, Never>?) in
                    state.isCompleted = true
                    let pending = state.finalContinuation
                    state.finalContinuation = nil
                    return (state.latestText, pending)
                }
                cont?.resume(returning: text)
            }
        }

        let shouldCancelImmediately: Bool = lock.withLock { state in
            if state.isCompleted {
                return true
            }
            state.task = task
            return false
        }
        if shouldCancelImmediately {
            task.cancel()
        }
    }

    func append(buffer: AVAudioPCMBuffer) {
        let request = lock.withLock { $0.request }
        request?.append(buffer)
    }

    func finish() async -> String {
        let (request, immediateText) = lock.withLock { state -> (SFSpeechAudioBufferRecognitionRequest?, String?) in
            let req = state.request
            if state.task == nil || state.isCompleted {
                return (req, state.latestText)
            }
            return (req, nil)
        }
        request?.endAudio()

        let finalText: String
        if let immediateText {
            finalText = immediateText
        } else {
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                self?.completePendingFinish()
            }
            finalText = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: String? = self.lock.withLock { state in
                        if state.isCompleted || state.task == nil || state.finalContinuation != nil || Task.isCancelled {
                            state.isCompleted = true
                            return state.latestText
                        }
                        state.finalContinuation = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                timeoutTask.cancel()
                self.completePendingFinish()
            }
            timeoutTask.cancel()
        }

        let (taskToFinish, staleCont, latest) = lock.withLock { state -> (SFSpeechRecognitionTask?, CheckedContinuation<String, Never>?, String) in
            state.isCompleted = true
            let task = state.task
            let cont = state.finalContinuation
            state.task = nil
            state.request = nil
            state.finalContinuation = nil
            return (task, cont, state.latestText)
        }
        taskToFinish?.finish()
        staleCont?.resume(returning: latest)
        return finalText
    }

    private func completePendingFinish() {
        let (cont, text) = lock.withLock { state -> (CheckedContinuation<String, Never>?, String) in
            state.isCompleted = true
            let pending = state.finalContinuation
            state.finalContinuation = nil
            return (pending, state.latestText)
        }
        cont?.resume(returning: text)
    }

    func cancelSynchronously() {
        let (task, request, cont, latest) = lock.withLock { state -> (SFSpeechRecognitionTask?, SFSpeechAudioBufferRecognitionRequest?, CheckedContinuation<String, Never>?, String) in
            state.isCompleted = true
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

    func cancel() async {
        cancelSynchronously()
    }
}
