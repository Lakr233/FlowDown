import AVFoundation
@testable import FlowDown
import Foundation
import Testing

// Gated with the app-wide suites: each test wipes the shared AudioTranscoder working directory, which other suites
// (KWWKToolBridgeTests' audio tool results, for one) transcode into at the same time.
@Suite(.serialized, .globalAppState)
struct AudioTranscoderTests {
    @Test
    func `m4a data and disk URLs transcode cleanly even with a wrong extension`() async throws {
        cleanTranscoderRoot()
        let wrongExt = try await AudioTranscoder.transcode(data: Data(contentsOf: fixtureM4AURL), fileExtension: "bin")
        #expect(wrongExt.format == "m4a" && !wrongExt.data.isEmpty && wrongExt.duration > 0)
        #expect(try transcoderWorkingDirectories().isEmpty)

        cleanTranscoderRoot()
        let inputURL = FileManager.default.temporaryDirectory.appendingPathComponent("AudioTranscoderInput-\(UUID().uuidString)").appendingPathExtension("m4a")
        try Data(contentsOf: fixtureM4AURL).write(to: inputURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: inputURL) }

        let fromURL = try await AudioTranscoder.transcode(url: inputURL)
        #expect(fromURL.format == "m4a" && !fromURL.data.isEmpty && fromURL.duration > 0)
        #expect(try transcoderWorkingDirectories().isEmpty)
    }

    @Test
    func `compressed wav output is normalized to mono 8k`() async throws {
        cleanTranscoderRoot()
        let result = try await AudioTranscoder.transcode(data: makeWAVData(sampleRate: 44100, channelCount: 2, duration: 0.25), fileExtension: "wav", output: .compressedQualityWAV)
        let format = try inspectAudioFormat(data: result.data, pathExtension: result.format)
        #expect(result.format == "wav" && result.duration > 0 && Int(format.sampleRate.rounded()) == 8000 && Int(format.channelCount) == 1)
        #expect(try transcoderWorkingDirectories().isEmpty)
    }

    @Test
    func `invalid audio bytes throw asset not supported and clean temporary directories`() async throws {
        cleanTranscoderRoot()
        do {
            _ = try await AudioTranscoder.transcode(data: Data("definitely-not-audio".utf8), fileExtension: "dat")
            Issue.record("Expected invalid audio data to be rejected.")
        } catch AudioTranscoderError.assetNotSupported {
        } catch {
            Issue.record("Expected AudioTranscoderError.assetNotSupported, got \(error).")
        }
        #expect(try transcoderWorkingDirectories().isEmpty)
    }
}

private extension AudioTranscoderTests {
    var fixtureM4AURL: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sample.m4a") }
    var transcoderRoot: URL { disposableResourcesDir.appendingPathComponent("AudioTranscoder", isDirectory: true) }

    func cleanTranscoderRoot() { try? FileManager.default.removeItem(at: transcoderRoot) }

    func transcoderWorkingDirectories() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: transcoderRoot.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: transcoderRoot, includingPropertiesForKeys: nil)
    }

    func inspectAudioFormat(data: Data, pathExtension: String) throws -> AVAudioFormat {
        let url = disposableResourcesDir.appendingPathComponent("AudioTranscoderInspect-\(UUID().uuidString)").appendingPathExtension(pathExtension)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        return try AVAudioFile(forReading: url).fileFormat
    }

    func makeWAVData(sampleRate: Int, channelCount: Int, duration: Double) -> Data {
        let frameCount = max(Int(Double(sampleRate) * duration), 1)
        let blockAlign = channelCount * 2
        let amplitude = Double(Int16.max) * 0.25
        var pcm = Data(capacity: frameCount * blockAlign)
        for frame in 0 ..< frameCount {
            let sample = Int16((sin((2 * .pi * Double(frame) * 440.0) / Double(sampleRate)) * amplitude).rounded())
            for _ in 0 ..< channelCount { appendLE(UInt16(bitPattern: sample), to: &pcm) }
        }
        var data = Data(capacity: 44 + pcm.count)
        data.append(Data("RIFF".utf8))
        appendLE(UInt32(36 + pcm.count), to: &data)
        data.append(Data("WAVEfmt ".utf8))
        appendLE(UInt32(16), to: &data)
        appendLE(UInt16(1), to: &data)
        appendLE(UInt16(channelCount), to: &data)
        appendLE(UInt32(sampleRate), to: &data)
        appendLE(UInt32(sampleRate * blockAlign), to: &data)
        appendLE(UInt16(blockAlign), to: &data)
        appendLE(UInt16(16), to: &data)
        data.append(Data("data".utf8))
        appendLE(UInt32(pcm.count), to: &data)
        data.append(pcm)
        return data
    }

    func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
