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
    static let maxDurationSeconds: TimeInterval = 300
    static let maxPCMByteCount: Int = 300 * 16_000 * 2
    /// Shorter recordings come from touching the microphone by accident.
    static let minPCMByteCount: Int = 16_000 * 2 * 3 / 10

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

    /// The recording with silence after it, when it is shorter than the second ChatGPT needs, else nil. A recording made in
    /// FlowDown has other parts of the header before its samples.
    static func filledToOneSecond(_ recording: URL) throws -> Data? {
        let wav = try Data(contentsOf: recording, options: .mappedIfSafe)
        func size(at offset: Int) -> Int {
            wav[offset ..< offset + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        var chunk = 12
        while chunk + 8 <= wav.count, wav[chunk ..< chunk + 4] != Data("data".utf8) {
            chunk += 8 + size(at: chunk + 4)
            chunk += chunk % 2
        }
        guard chunk + 8 <= wav.count else { return nil }
        // To the end of the file: the header of an interrupted recording is behind.
        let samples = wav[(chunk + 8)...]
        let second = Int(sampleRate) * Int(channelCount) * Int(bitsPerSample / 8)
        guard samples.count < second else { return nil }
        return makeHeader(dataByteCount: UInt32(second)) + samples + Data(count: second - samples.count)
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

/// What an earlier session left for the keyboard.
enum KeyboardPendingRecording: Equatable, Sendable {
    /// A recording nobody turned into text yet.
    case recording(URL)
    /// Text of a recording made inside FlowDown.
    case transcript(String)
}

/// `<group.wiki.qaq>/FlowDown/Keyboard/`: the last recording until its text is inserted, and text from FlowDown.
struct KeyboardRecoveryStore: Sendable {
    private struct Transcript: Codable {
        let text: String
        let createdAt: Date
    }

    static let maxRecordingAge: TimeInterval = 24 * 60 * 60
    static let maxTranscriptAge: TimeInterval = 30 * 60
    /// Longer than any transcription takes: a file untouched for this long is not in use, in the keyboard or in FlowDown.
    static let maxTranscriptionDuration: TimeInterval = 10 * 60

    let directoryURL: URL?

    init(directoryURL: URL? = AppGroup.sharedKeyboardDirectoryURL) {
        self.directoryURL = directoryURL
    }

    var recordingURL: URL? {
        directoryURL?.appendingPathComponent("recovery.wav", isDirectory: false)
    }

    /// Tells one recording from the next, because the keyboard and FlowDown write to the same place.
    var recordingID: Int? {
        guard let recordingURL, let attributes = try? FileManager.default.attributesOfItem(atPath: recordingURL.path) else { return nil }
        return (attributes[.systemFileNumber] as? NSNumber)?.intValue
    }

    private var transcriptURL: URL? {
        directoryURL?.appendingPathComponent("fallback-transcript.json", isDirectory: false)
    }

    /// Written next to the recording by build 723 and earlier.
    private var formerDraftURL: URL? {
        directoryURL?.appendingPathComponent("recovery.txt", isDirectory: false)
    }

    func saveTranscript(_ text: String, now: Date = .now) {
        guard let transcriptURL, let data = try? JSONEncoder().encode(Transcript(text: text, createdAt: now)) else { return }
        try? AppGroup.ensureDirectoryExcludedFromBackup(transcriptURL.deletingLastPathComponent())
        try? data.write(to: transcriptURL, options: .atomic)
    }

    func loadPending(now: Date = .now) -> KeyboardPendingRecording? {
        if let transcriptURL, let data = try? Data(contentsOf: transcriptURL) {
            if let transcript = try? JSONDecoder().decode(Transcript.self, from: data),
               now.timeIntervalSince(transcript.createdAt) <= Self.maxTranscriptAge, !transcript.text.isEmpty
            {
                return .transcript(transcript.text)
            }
            try? FileManager.default.removeItem(at: transcriptURL)
        }
        guard let recordingURL, let attributes = try? FileManager.default.attributesOfItem(atPath: recordingURL.path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let modified = attributes[.modificationDate] as? Date ?? now
        guard size - KeyboardWAVRecorder.headerByteCount >= KeyboardWAVRecorder.minPCMByteCount,
              now.timeIntervalSince(modified) <= Self.maxRecordingAge
        else {
            clear()
            return nil
        }
        return .recording(recordingURL)
    }

    /// False once the keyboard has transcribed this recording or begun another one. Looks at `id` first, because
    /// `loadPending()` removes a recording that has only just begun.
    func isPending(_ id: Int?) -> Bool {
        guard id == recordingID, case .recording = loadPending() else { return false }
        return true
    }

    /// Called when FlowDown starts. Goes by age only, because the keyboard may be recording or transcribing right now.
    func removeExpired() {
        for (url, age) in [(recordingURL, Self.maxRecordingAge), (formerDraftURL, Self.maxRecordingAge), (transcriptURL, Self.maxTranscriptAge)] {
            url?.removeFile(olderThan: age + Self.maxTranscriptionDuration)
        }
    }

    func clear() {
        for url in [recordingURL, transcriptURL, formerDraftURL].compactMap(\.self) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// The copy of a recording that is uploaded to a transcription service.
enum KeyboardUploadCopy {
    private static let prefix = "transcription-"

    static func makeURL(in directory: URL) -> URL {
        removeAbandoned(in: directory)
        return directory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: false)
    }

    /// A transcription removes its copy itself, unless the system ended the keyboard or FlowDown before that.
    static func removeAbandoned(in directory: URL = FileManager.default.temporaryDirectory) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(prefix) {
            file.removeFile(olderThan: KeyboardRecoveryStore.maxTranscriptionDuration)
        }
    }
}

private extension URL {
    func removeFile(olderThan age: TimeInterval) {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
              Date.now.timeIntervalSince(modified) > age
        else { return }
        try? FileManager.default.removeItem(at: self)
    }
}
