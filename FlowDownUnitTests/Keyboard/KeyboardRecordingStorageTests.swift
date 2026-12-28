@testable import FlowDown
import Foundation
import Testing

struct KeyboardRecordingStorageTests {
    private final class Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fd-kb-storage-\(UUID().uuidString)", isDirectory: true)

        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        var files: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []) }

        @discardableResult
        func write(_ name: String, bytes: Int = 1, minutesOld: Double = 0) throws -> URL {
            let file = url.appendingPathComponent(name)
            try Data(count: bytes).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -minutesOld * 60)], ofItemAtPath: file.path)
            return file
        }
    }

    private static let shortestRecording = KeyboardWAVRecorder.headerByteCount + KeyboardWAVRecorder.minPCMByteCount
    private static let minutesPerDay = 24.0 * 60

    @Test
    func `Starting FlowDown removes what expired`() throws {
        let folder = try Folder()
        for (name, age) in [("recovery.wav", Self.minutesPerDay), ("recovery.txt", Self.minutesPerDay), ("fallback-transcript.json", 30)] {
            try folder.write(name, bytes: Self.shortestRecording, minutesOld: age + 11)
        }
        KeyboardRecoveryStore(directoryURL: folder.url).removeExpired()
        #expect(folder.files.isEmpty)
    }

    @Test
    func `Starting FlowDown leaves alone what the keyboard may be using`() throws {
        let folder = try Folder()
        let store = KeyboardRecoveryStore(directoryURL: folder.url)

        // Only just begun: nothing but the header.
        try folder.write("recovery.wav", bytes: KeyboardWAVRecorder.headerByteCount)
        store.removeExpired()
        #expect(folder.files == ["recovery.wav"])

        // It expired while it was being transcribed.
        try folder.write("recovery.wav", bytes: Self.shortestRecording, minutesOld: Self.minutesPerDay + 5)
        store.removeExpired()
        #expect(folder.files == ["recovery.wav"])
    }

    @Test
    func `A recording too short to hold words is not kept`() throws {
        let folder = try Folder()
        let store = KeyboardRecoveryStore(directoryURL: folder.url)
        let recording = try folder.write("recovery.wav", bytes: Self.shortestRecording)
        #expect(store.loadPending() == .recording(recording))
        try folder.write("recovery.wav", bytes: Self.shortestRecording - 1)
        #expect(store.loadPending() == nil)
        #expect(folder.files.isEmpty)
    }

    @Test
    func `FlowDown notices that the keyboard has dealt with the recording`() throws {
        let folder = try Folder()
        let store = KeyboardRecoveryStore(directoryURL: folder.url)
        #expect(!store.isPending(store.recordingID))
        let recording = try folder.write("recovery.wav", bytes: Self.shortestRecording)
        let id = store.recordingID
        #expect(store.isPending(id))

        store.saveTranscript("Hello")
        #expect(!store.isPending(id))

        store.clear()
        #expect(!store.isPending(id))

        // The next recording of the keyboard goes on.
        let recorder = try KeyboardWAVRecorder(fileURL: recording)
        #expect(!store.isPending(id))
        #expect(folder.files == ["recovery.wav"])
        recorder.close()
    }

    @Test
    func `Upload copies left behind are removed before the next one, but none that may be uploading`() throws {
        let folder = try Folder()
        try folder.write("transcription-abandoned", minutesOld: 11)
        try folder.write("transcription-uploading", minutesOld: 9)
        try folder.write("something-else", minutesOld: 11)

        let next = KeyboardUploadCopy.makeURL(in: folder.url)
        #expect(folder.files == ["transcription-uploading", "something-else"])

        try folder.write(next.lastPathComponent, minutesOld: 11)
        KeyboardUploadCopy.removeAbandoned(in: folder.url)
        #expect(folder.files == ["transcription-uploading", "something-else"])
    }

    #if !targetEnvironment(macCatalyst)
        @Test @MainActor
        func `The page in FlowDown does not ask the person to open FlowDown`() {
            typealias Page = KeyboardFallbackRecordController
            #expect(Page.message(for: .signInExpired, from: .openRouter) == SubscriptionError.signInExpired(.openRouter).errorDescription)
            #expect(Page.message(for: .usageLimit, from: .googleAIUltra) == SubscriptionError.usageLimitReached(.googleAIUltra).errorDescription)
            for failure in [KeyboardServiceFailure.signInExpired, .usageLimit, .speechNotAllowed] {
                #expect(Page.message(for: failure, from: nil) != KeyboardViewSnapshot(state: .retry(failure)).caption)
            }
        }
    #endif
}
