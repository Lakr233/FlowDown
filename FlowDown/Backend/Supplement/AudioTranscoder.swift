@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

enum AudioTranscoderError: Error, LocalizedError {
    case assetNotSupported
    case exportFailed(String)
    case readerWriterFailed(String)

    var errorDescription: String? {
        switch self {
        case .assetNotSupported: String(localized: "This audio asset is not supported.")
        case .exportFailed: String(localized: "Failed to export the audio recording.")
        case .readerWriterFailed: String(localized: "Failed to transcode the audio recording.")
        }
    }
}

enum AudioTranscoder {
    enum OutputFormat {
        case mediumQualityM4A, compressedQualityWAV

        var fileType: AVFileType { self == .mediumQualityM4A ? .m4a : .wav }
        var fileExtension: String { self == .mediumQualityM4A ? "m4a" : "wav" }
        var targetSampleRate: Double { self == .mediumQualityM4A ? 16000.0 : 8000.0 }
        func targetChannelCount(from detected: Int) -> Int { self == .mediumQualityM4A ? max(1, min(detected > 0 ? detected : 1, 2)) : 1 }

        func readerOutputSettings(sampleRate: Double, channelCount: Int) -> [String: Any] {
            [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channelCount,
             AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false]
        }

        func writerOutputSettings(sampleRate: Double, channelCount: Int) -> [String: Any] {
            guard self == .mediumQualityM4A else { return readerOutputSettings(sampleRate: sampleRate, channelCount: channelCount) }
            return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channelCount,
                    AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue, AVEncoderBitRateKey: max(64000 * max(channelCount, 1), 64000)]
        }
    }

    struct Result {
        let data: Data
        let duration: TimeInterval
        let format: String
    }

    static func transcode(url: URL, output: OutputFormat = .mediumQualityM4A) async throws -> Result {
        try await transcode(data: Data(contentsOf: url), fileExtension: url.pathExtension.isEmpty ? nil : url.pathExtension, output: output)
    }

    static func transcode(data: Data, fileExtension: String?, output: OutputFormat = .mediumQualityM4A) async throws -> Result {
        let directory = disposableResourcesDir.appendingPathComponent("AudioTranscoder", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let provided = fileExtension?.nilIfEmpty?.lowercased()
        let inputURL = provided.map { directory.appendingPathComponent("input").appendingPathExtension($0) } ?? directory.appendingPathComponent("input")
        try data.write(to: inputURL, options: .atomic)
        let sourceURL = try await resolveSourceURL(for: data, originalURL: inputURL, providedExtension: provided, workingDirectory: directory)

        let asset = AVURLAsset(url: sourceURL)
        guard try await asset.load(.isExportable), let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AudioTranscoderError.assetNotSupported
        }
        let detectedChannels = (try await track.load(.formatDescriptions)).compactMap { desc -> Int? in
            guard CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Audio,
                  let stream = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
            else { return nil }
            let channels = Int(stream.mChannelsPerFrame)
            return channels > 0 ? channels : nil
        }.first ?? 0

        if let exported = try await exportUsingAssetExportSession(asset: asset, output: output, workingDirectory: directory) { return exported }
        return try await exportUsingReaderWriter(
            asset: asset, track: track, sampleRate: output.targetSampleRate,
            channelCount: output.targetChannelCount(from: detectedChannels), output: output, workingDirectory: directory,
        )
    }

    private static func exportUsingAssetExportSession(asset: AVAsset, output: OutputFormat, workingDirectory: URL) async throws -> Result? {
        guard output == .mediumQualityM4A else { return nil }
        var visited: Set<String> = []
        let presets = [AVAssetExportPresetAppleM4A, AVAssetExportPresetMediumQuality, AVAssetExportPresetPassthrough] + AVAssetExportSession.allExportPresets()

        for preset in presets where visited.insert(preset).inserted {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset), session.supportedFileTypes.contains(output.fileType) else { continue }
            let outputURL = workingDirectory.appendingPathComponent("export").appendingPathExtension(output.fileExtension)
            try? FileManager.default.removeItem(at: outputURL)
            session.outputFileType = output.fileType
            session.outputURL = outputURL
            session.shouldOptimizeForNetworkUse = true
            session.audioTimePitchAlgorithm = .timeDomain
            do {
                nonisolated(unsafe) let exportSession = session
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    exportSession.exportAsynchronously {
                        switch exportSession.status {
                        case .completed: cont.resume(returning: ())
                        case .cancelled: cont.resume(throwing: AudioTranscoderError.exportFailed("Cancelled"))
                        default: cont.resume(throwing: AudioTranscoderError.exportFailed(exportSession.error?.localizedDescription ?? "Unknown Error"))
                        }
                    }
                }
            } catch AudioTranscoderError.exportFailed { continue }

            let duration = try await loadDurationSeconds(of: asset)
            var lastError: Error?
            var exportedData: Data?
            for attempt in 0 ..< 20 {
                do {
                    exportedData = try Data(contentsOf: outputURL)
                    break
                } catch {
                    lastError = error
                    if attempt < 19 { try await Task.sleep(for: .milliseconds(50)) }
                }
            }
            guard let data = exportedData else { throw lastError ?? AudioTranscoderError.exportFailed("Exported file was not created.") }
            try? FileManager.default.removeItem(at: outputURL)
            return Result(data: data, duration: duration, format: output.fileExtension)
        }
        return nil
    }

    private static func exportUsingReaderWriter(
        asset: AVAsset, track: AVAssetTrack, sampleRate: Double, channelCount: Int, output: OutputFormat, workingDirectory: URL,
    ) async throws -> Result {
        nonisolated(unsafe) let reader = try AVAssetReader(asset: asset)
        nonisolated(unsafe) let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: output.readerOutputSettings(sampleRate: sampleRate, channelCount: channelCount))
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else { throw AudioTranscoderError.readerWriterFailed("Unable to add reader output") }
        reader.add(readerOutput)

        let outputURL = workingDirectory.appendingPathComponent("writer").appendingPathExtension(output.fileExtension)
        try? FileManager.default.removeItem(at: outputURL)
        nonisolated(unsafe) let writer = try AVAssetWriter(outputURL: outputURL, fileType: output.fileType)
        nonisolated(unsafe) let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: output.writerOutputSettings(sampleRate: sampleRate, channelCount: channelCount))
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else { throw AudioTranscoderError.readerWriterFailed("Unable to add writer input") }
        writer.add(writerInput)

        let duration = try await loadDurationSeconds(of: asset)
        return try await withCheckedThrowingContinuation { cont in
            let queue = DispatchQueue(label: "AudioTranscoder.Writer")
            let finish: @Sendable (Error?) -> Void = { error in
                if let error { return cont.resume(throwing: error) }
                do {
                    let data = try Data(contentsOf: outputURL)
                    try? FileManager.default.removeItem(at: outputURL)
                    cont.resume(returning: Result(data: data, duration: duration, format: output.fileExtension))
                } catch { cont.resume(throwing: AudioTranscoderError.readerWriterFailed(error.localizedDescription)) }
            }
            guard writer.startWriting() else { return finish(writer.error ?? AudioTranscoderError.readerWriterFailed("Failed to start writer")) }
            guard reader.startReading() else { return finish(reader.error ?? AudioTranscoderError.readerWriterFailed("Failed to start reader")) }
            writer.startSession(atSourceTime: .zero)
            writerInput.requestMediaDataWhenReady(on: queue) {
                while writerInput.isReadyForMoreMediaData {
                    if let buffer = readerOutput.copyNextSampleBuffer() {
                        if !writerInput.append(buffer) { return finish(writer.error ?? AudioTranscoderError.readerWriterFailed("Failed to append audio sample")) }
                    } else {
                        writerInput.markAsFinished()
                        writer.finishWriting { finish(writer.status == .completed ? nil : (writer.error ?? AudioTranscoderError.readerWriterFailed("Writer failed"))) }
                        break
                    }
                }
            }
        }
    }

    private static func resolveSourceURL(for data: Data, originalURL: URL, providedExtension: String?, workingDirectory: URL) async throws -> URL {
        func canDecode(_ url: URL) async -> Bool { (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty) == false }
        if await canDecode(originalURL) { return originalURL }

        var seen: Set<String> = []
        let rawExtensions = (providedExtension.map { [$0] + (UTType(filenameExtension: $0)?.tags[.filenameExtension] ?? []) } ?? [])
            + ["m4a", "aac", "mp3", "wav", "flac", "aiff", "aif", "caf", "ogg", "opus", "amr", "wma"]
        for ext in rawExtensions {
            guard let normalized = ext.nilIfEmpty?.lowercased(), seen.insert(normalized).inserted else { continue }
            let candidateURL = workingDirectory.appendingPathComponent("input").appendingPathExtension(normalized)
            guard candidateURL != originalURL else { continue }
            try? FileManager.default.removeItem(at: candidateURL)
            guard (try? data.write(to: candidateURL, options: .atomic)) != nil else { continue }
            if await canDecode(candidateURL) { return candidateURL }
        }
        throw AudioTranscoderError.assetNotSupported
    }

    private static func loadDurationSeconds(of asset: AVAsset) async throws -> TimeInterval {
        let seconds = CMTimeGetSeconds(try await asset.load(.duration))
        return seconds.isFinite ? seconds : 0
    }
}
