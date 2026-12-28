import Darwin
import Foundation
import os
import Storage

/// Evaluates available process memory via `os_proc_available_memory()` before launching WebKit capture.
struct KeyboardMemoryGate: Sendable {
    static let coldWebViewThresholdBytes: Int = 32 * 1024 * 1024
    static let warmWebViewThresholdBytes: Int = 24 * 1024 * 1024

    enum Decision: Equatable, Sendable {
        case allowed(availableBytes: Int)
        case insufficientMemory(availableBytes: Int, requiredBytes: Int)

        var isAllowed: Bool {
            if case .allowed = self { return true }
            return false
        }
    }

    let availableMemoryProvider: @Sendable () -> Int

    init(availableMemoryProvider: @escaping @Sendable () -> Int = { Int(os_proc_available_memory()) }) {
        self.availableMemoryProvider = availableMemoryProvider
    }

    func check(webViewLoaded: Bool) -> Decision {
        let required = webViewLoaded ? Self.warmWebViewThresholdBytes : Self.coldWebViewThresholdBytes
        let available = availableMemoryProvider()
        // `os_proc_available_memory()` returns 0 on macOS/simulator when jetsam limits are absent; allow only
        // when genuinely running outside a jetsam-bounded iOS process. On device it returns real available bytes.
        #if targetEnvironment(simulator)
            if available == 0 {
                return .allowed(availableBytes: required)
            }
        #endif
        if available >= required {
            return .allowed(availableBytes: available)
        }
        return .insufficientMemory(availableBytes: available, requiredBytes: required)
    }
}

/// Incremental 16 kHz Mono Int16 PCM WAV writer with periodic header patching so an interrupted extension
/// session leaves a valid WAV file on disk for recovery.
final class KeyboardWAVRecorder: @unchecked Sendable {
    static let sampleRate: UInt32 = 16_000
    static let channelCount: UInt16 = 1
    static let bitsPerSample: UInt16 = 16
    static let headerByteCount = 44
    static let maxRecommendedDurationSeconds: TimeInterval = 90
    static let maxMultimodalAudioBytes: Int = 3_500_000
    static let maxDurationSeconds: TimeInterval = 180
    static let maxPCMByteCount: Int = 180 * 16_000 * 2

    private let lock = OSAllocatedUnfairLock()
    private let fileURL: URL
    private let patchIntervalSeconds: TimeInterval
    private let maxPCMByteLimit: Int
    private var fileHandle: FileHandle?
    private var totalPCMBytes: UInt32 = 0
    private var lastPatchDate: Date = .distantPast
    private var isClosed = false

    init(
        fileURL: URL,
        patchIntervalSeconds: TimeInterval = 0.5,
        maxPCMByteCount: Int = KeyboardWAVRecorder.maxPCMByteCount,
    ) throws {
        self.fileURL = fileURL
        self.patchIntervalSeconds = patchIntervalSeconds
        // Guarantee even-byte alignment for 16-bit mono PCM samples.
        let clampedLimit = max(0, min(maxPCMByteCount, Int(UInt32.max) - Self.headerByteCount))
        maxPCMByteLimit = (clampedLimit / 2) * 2
        let dir = fileURL.deletingLastPathComponent()
        try AppGroup.ensureDirectoryExcludedFromBackup(dir)
        let header = Self.makeHeader(dataByteCount: 0)
        try header.write(to: fileURL, options: .atomic)
        fileHandle = try FileHandle(forUpdating: fileURL)
        try fileHandle?.seekToEnd()
    }

    deinit {
        close()
    }

    var writtenPCMByteCount: Int {
        lock.withLock { Int(totalPCMBytes) }
    }

    var isAtCapacity: Bool {
        lock.withLock { Int(totalPCMBytes) >= maxPCMByteLimit }
    }

    var recordedDurationSeconds: TimeInterval {
        let bytesPerSecond = Double(Self.sampleRate) * Double(Self.channelCount) * Double(Self.bitsPerSample / 8)
        return Double(writtenPCMByteCount) / bytesPerSecond
    }

    func appendPCM16(_ data: Data, now: Date = .now) {
        guard !data.isEmpty else { return }
        lock.withLock {
            guard !isClosed, let handle = fileHandle else { return }
            let remainingCapacity = max(0, maxPCMByteLimit - Int(totalPCMBytes))
            guard remainingCapacity >= 2 else { return }
            let alignedWritableCount = (min(data.count, remainingCapacity) / 2) * 2
            guard alignedWritableCount > 0 else { return }
            let chunk = alignedWritableCount == data.count ? data : data.prefix(alignedWritableCount)
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: chunk)
                totalPCMBytes += UInt32(chunk.count)
                let reachedCap = Int(totalPCMBytes) >= maxPCMByteLimit
                if reachedCap || now.timeIntervalSince(lastPatchDate) >= patchIntervalSeconds {
                    try patchHeaderLocked(handle: handle)
                    lastPatchDate = now
                }
            } catch {
                // Keep prior valid WAV header intact if disk write fails.
            }
        }
    }

    @discardableResult
    func finish() -> URL {
        lock.withLock {
            guard !isClosed, let handle = fileHandle else { return fileURL }
            try? patchHeaderLocked(handle: handle)
            try? handle.synchronize()
            try? handle.close()
            fileHandle = nil
            isClosed = true
            return fileURL
        }
    }

    func close() {
        _ = finish()
    }

    private func patchHeaderLocked(handle: FileHandle) throws {
        let header = Self.makeHeader(dataByteCount: totalPCMBytes)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        try handle.seekToEnd()
    }

    static func makeHeader(
        dataByteCount: UInt32,
        sampleRate: UInt32 = sampleRate,
        channels: UInt16 = channelCount,
        bitsPerSample: UInt16 = bitsPerSample,
    ) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let chunkSize = UInt32(36) &+ dataByteCount

        var data = Data(capacity: headerByteCount)
        data.append(contentsOf: "RIFF".utf8)
        data.appendLittleEndian(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(channels)
        data.appendLittleEndian(sampleRate)
        data.appendLittleEndian(byteRate)
        data.appendLittleEndian(blockAlign)
        data.appendLittleEndian(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        data.appendLittleEndian(dataByteCount)
        return data
    }

    static func readHeaderDataByteCount(from wavData: Data) -> UInt32? {
        guard wavData.count >= headerByteCount else { return nil }
        let base = wavData.startIndex
        guard String(decoding: wavData[base ..< base + 4], as: UTF8.self) == "RIFF",
              String(decoding: wavData[base + 8 ..< base + 12], as: UTF8.self) == "WAVE",
              String(decoding: wavData[base + 36 ..< base + 40], as: UTF8.self) == "data"
        else { return nil }
        return wavData.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
    }

    /// Computes normalized RMS amplitude in `0...1` for a 16-bit signed little-endian PCM buffer.
    static func normalizedLevel(forPCM16 data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        data.withUnsafeBytes { raw in
            for i in 0 ..< sampleCount {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self))
                let normalized = Double(sample) / 32768.0
                sumSquares += normalized * normalized
            }
        }
        let rms = sqrt(sumSquares / Double(sampleCount))
        return Float(min(1.0, max(0.0, rms * 3.6)))
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

/// Pending draft persisted on disk when a recording is interrupted or completed inside the main app fallback flow.
struct KeyboardRecoveryDraft: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case interruptedRecording
        case mainAppFallback
    }

    let text: String
    let createdAt: Date
    let source: Source
    let wavFileName: String?
}

/// Manages `<group.wiki.qaq>/FlowDown/Keyboard/` recovery artifacts and fallback handoff files.
struct KeyboardRecoveryStore: Sendable {
    static let maxRecoveryAge: TimeInterval = 24 * 60 * 60
    static let maxFallbackAge: TimeInterval = 30 * 60
    static let defaultLiveTextThrottleInterval: TimeInterval = 0.5

    let directoryURL: URL?
    private let liveTextWriter: LiveTextWriter

    init(
        directoryURL: URL? = AppGroup.sharedKeyboardDirectoryURL,
        throttleInterval: TimeInterval = KeyboardRecoveryStore.defaultLiveTextThrottleInterval,
    ) {
        self.directoryURL = directoryURL
        liveTextWriter = LiveTextWriter(throttleInterval: max(0, throttleInterval))
    }

    var recoveryWAVURL: URL? {
        directoryURL?.appendingPathComponent("recovery.wav", isDirectory: false)
    }

    var recoveryTextURL: URL? {
        directoryURL?.appendingPathComponent("recovery.txt", isDirectory: false)
    }

    var fallbackTranscriptURL: URL? {
        directoryURL?.appendingPathComponent("fallback-transcript.json", isDirectory: false)
    }

    /// Returns the file size in bytes using `FileManager.default.attributesOfItem`, avoiding reading large WAVs into memory.
    static func fileSizeBytes(at url: URL) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        if let number = attrs[.size] as? NSNumber {
            return number.intValue
        }
        return attrs[.size] as? Int
    }

    func fileSizeBytes(at url: URL) -> Int? {
        Self.fileSizeBytes(at: url)
    }

    /// Throttles live transcript writes (default: max once per 500 ms) and dispatches atomic disk I/O off the main thread.
    func saveLiveRecoveryText(_ text: String) {
        guard let url = recoveryTextURL else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        liveTextWriter.enqueue(text: trimmed, to: url)
    }

    /// Immediately persists recovery text synchronously on the serial I/O queue (use on teardown/disappear).
    func saveRecoveryTextImmediately(_ text: String) {
        guard let url = recoveryTextURL else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        liveTextWriter.writeImmediately(text: trimmed, to: url)
    }

    /// Flushes any throttled or in-flight background recovery text writes synchronously.
    func flushPendingWrites() {
        guard let url = recoveryTextURL else { return }
        liveTextWriter.flush(to: url)
    }

    func saveFallbackTranscript(_ text: String, now: Date = .now) {
        guard let url = fallbackTranscriptURL else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? AppGroup.ensureDirectoryExcludedFromBackup(url.deletingLastPathComponent())
        let draft = KeyboardRecoveryDraft(text: trimmed, createdAt: now, source: .mainAppFallback, wavFileName: nil)
        if let encoded = try? JSONEncoder().encode(draft) {
            try? encoded.write(to: url, options: .atomic)
        }
    }

    func loadPendingDraft(now: Date = .now) -> KeyboardRecoveryDraft? {
        flushPendingWrites()
        let fm = FileManager.default
        if let fallbackURL = fallbackTranscriptURL,
           let data = try? Data(contentsOf: fallbackURL),
           let draft = try? JSONDecoder().decode(KeyboardRecoveryDraft.self, from: data)
        {
            if now.timeIntervalSince(draft.createdAt) <= Self.maxFallbackAge,
               !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return draft
            }
            try? fm.removeItem(at: fallbackURL)
        }

        guard let wavURL = recoveryWAVURL, let textURL = recoveryTextURL else { return nil }
        let hasWAV = fm.fileExists(atPath: wavURL.path)
        let text = (try? String(contentsOf: textURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Only surface a recovery draft when recoverable text is actually present.
        // Clean up empty-text orphan WAV / empty text files when idle.
        guard !text.isEmpty else {
            if hasWAV { try? fm.removeItem(at: wavURL) }
            if fm.fileExists(atPath: textURL.path) { try? fm.removeItem(at: textURL) }
            return nil
        }

        let referenceURL = hasWAV ? wavURL : textURL
        let modifiedDate = (try? fm.attributesOfItem(atPath: referenceURL.path)[.modificationDate] as? Date) ?? now
        if now.timeIntervalSince(modifiedDate) > Self.maxRecoveryAge {
            clearRecoveryArtifacts()
            return nil
        }

        let hasValidWAV: Bool = if hasWAV {
            (Self.fileSizeBytes(at: wavURL) ?? 0) > KeyboardWAVRecorder.headerByteCount
        } else {
            false
        }

        return KeyboardRecoveryDraft(
            text: text,
            createdAt: modifiedDate,
            source: .interruptedRecording,
            wavFileName: hasValidWAV ? wavURL.lastPathComponent : nil,
        )
    }

    func clearRecoveryArtifacts() {
        liveTextWriter.cancelAndDrain()
        let fm = FileManager.default
        if let wavURL = recoveryWAVURL { try? fm.removeItem(at: wavURL) }
        if let textURL = recoveryTextURL { try? fm.removeItem(at: textURL) }
        if let fallbackURL = fallbackTranscriptURL { try? fm.removeItem(at: fallbackURL) }
    }
}

private final class LiveTextWriter: @unchecked Sendable {
    private struct State {
        var lastWriteDate: Date?
        var pendingText: String?
        var pendingWorkItem: DispatchWorkItem?
        var generation: UInt64 = 0
    }

    private let throttleInterval: TimeInterval
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "wiki.qaq.flow.keyboard.recovery-text", qos: .utility)

    init(throttleInterval: TimeInterval) {
        self.throttleInterval = throttleInterval
    }

    func enqueue(text: String, to url: URL) {
        let now = Date()
        enum ScheduleAction {
            case writeNow(generation: UInt64)
            case scheduleAfter(delay: TimeInterval, generation: UInt64)
            case coalesced
        }

        let action: ScheduleAction = lock.withLock { state in
            let generation = state.generation
            if throttleInterval <= 0 || state.lastWriteDate == nil || now.timeIntervalSince(state.lastWriteDate!) >= throttleInterval {
                state.pendingWorkItem?.cancel()
                state.pendingWorkItem = nil
                state.pendingText = nil
                state.lastWriteDate = now
                return .writeNow(generation: generation)
            }
            state.pendingText = text
            if state.pendingWorkItem == nil {
                let remaining = max(0.01, throttleInterval - now.timeIntervalSince(state.lastWriteDate!))
                return .scheduleAfter(delay: remaining, generation: generation)
            }
            return .coalesced
        }

        switch action {
        case let .writeNow(generation):
            queue.async { [weak self] in
                self?.performWriteIfCurrent(text: text, to: url, generation: generation)
            }
        case let .scheduleAfter(delay, generation):
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let payload: String? = self.lock.withLock { state in
                    state.pendingWorkItem = nil
                    guard state.generation == generation, let pending = state.pendingText else { return nil }
                    state.pendingText = nil
                    state.lastWriteDate = Date()
                    return pending
                }
                if let payload {
                    self.performWriteIfCurrent(text: payload, to: url, generation: generation)
                }
            }
            let shouldSchedule = lock.withLock { state -> Bool in
                guard state.generation == generation, state.pendingWorkItem == nil else { return false }
                state.pendingWorkItem = item
                return true
            }
            if shouldSchedule {
                queue.asyncAfter(deadline: .now() + delay, execute: item)
            }
        case .coalesced:
            break
        }
    }

    func writeImmediately(text: String, to url: URL) {
        let generation = lock.withLock { state -> UInt64 in
            state.generation &+= 1
            state.pendingWorkItem?.cancel()
            state.pendingWorkItem = nil
            state.pendingText = nil
            state.lastWriteDate = Date()
            return state.generation
        }
        queue.sync {
            performWriteIfCurrent(text: text, to: url, generation: generation)
        }
    }

    func flush(to url: URL) {
        let pendingPayload: (String, UInt64)? = lock.withLock { state in
            state.pendingWorkItem?.cancel()
            state.pendingWorkItem = nil
            guard let pending = state.pendingText else { return nil }
            state.pendingText = nil
            state.lastWriteDate = Date()
            return (pending, state.generation)
        }
        queue.sync {
            if let (text, generation) = pendingPayload {
                performWriteIfCurrent(text: text, to: url, generation: generation)
            }
        }
    }

    func cancelAndDrain() {
        lock.withLock { state in
            state.generation &+= 1
            state.pendingWorkItem?.cancel()
            state.pendingWorkItem = nil
            state.pendingText = nil
            state.lastWriteDate = nil
        }
        queue.sync {}
    }

    private func performWriteIfCurrent(text: String, to url: URL, generation: UInt64) {
        guard lock.withLock({ $0.generation == generation }) else { return }
        try? AppGroup.ensureDirectoryExcludedFromBackup(url.deletingLastPathComponent())
        try? Data(text.utf8).write(to: url, options: .atomic)
    }
}
