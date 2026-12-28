import Foundation
import os

protocol KeyboardTranscribing: Sendable {
    /// The words exactly as they were said. The recording stays where it is.
    func transcribe(_ recording: URL, using account: KeyboardSubscriptionAccount) async -> Result<String, KeyboardServiceFailure>
}

/// Sends a finished recording to ChatGPT, which turns it into text. The request is prepared in a file and uploaded
/// from there, so the length of the recording does not decide how much memory the keyboard needs.
final class KeyboardTranscriptionService: KeyboardTranscribing, @unchecked Sendable {
    typealias Uploader = @Sendable (URLRequest, URL) async throws -> (Data, HTTPURLResponse)

    static let timeoutSeconds: TimeInterval = 45
    private static let endpoint = URL(string: "https://chatgpt.com/backend-api/transcribe")!

    private static let log = os.Logger(subsystem: "wiki.qaq.flow.keyboard", category: "Transcription")

    private let request: KeyboardAuthorizedRequest
    private let uploader: Uploader
    private let temporaryDirectory: URL

    init(
        credentialManager: KeyboardCredentialManager = KeyboardCredentialManager(),
        timeoutSeconds: TimeInterval = timeoutSeconds,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        uploader: Uploader? = nil,
    ) {
        request = KeyboardAuthorizedRequest(credentialManager: credentialManager, timeout: timeoutSeconds)
        self.temporaryDirectory = temporaryDirectory
        if let uploader {
            self.uploader = uploader
        } else {
            let session = KeyboardTextActionService.makeSession(timeout: timeoutSeconds)
            self.uploader = { request, file in
                let (data, response) = try await session.upload(for: request, fromFile: file)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                return (data, http)
            }
        }
    }

    func transcribe(_ recording: URL, using account: KeyboardSubscriptionAccount) async -> Result<String, KeyboardServiceFailure> {
        guard account.provider == .chatGPT else { return .failure(.failed) }
        guard !account.isFormerChatGPTSignIn else { return .failure(.signInExpired) }
        let body = KeyboardUploadCopy.makeURL(in: temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: body) }
        let contentType: String
        let plan = KeyboardModelRouter.selectPlan(for: account)
        do {
            contentType = try Self.writeChatGPTBody(recording: recording, to: body)
        } catch {
            return .failure(.failed)
        }

        return await request.run(account: account) { [uploader] credential, remaining in
            guard let token = credential.tokens?.access, !token.isEmpty, !credential.isFormerChatGPTSignIn else { return .failure(.signInExpired) }
            var request = URLRequest(url: Self.endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = remaining
            for (key, value) in KeyboardTextActionService.providerHeaders(for: plan, account: account, credential: credential, token: token) {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            do {
                let (data, http) = try await uploader(request, body)
                // Set by the bot check in front of ChatGPT, whatever the status is.
                let isMitigated = http.value(forHTTPHeaderField: "cf-mitigated") != nil
                Self.log.notice("ChatGPT answered \(http.statusCode, privacy: .public), cf-mitigated: \(isMitigated, privacy: .public)")
                if isMitigated || http.statusCode == 403 { return .failure(.refused) }
                guard (200 ..< 300).contains(http.statusCode) else {
                    return .failure(KeyboardTextActionService.classify(statusCode: http.statusCode))
                }
                return Self.transcript(in: data)
            } catch {
                return .failure(KeyboardTextActionService.classify(error: error))
            }
        }
    }

    private static func transcript(in data: Data) -> Result<String, KeyboardServiceFailure> {
        if let failure = KeyboardTextActionService.embeddedErrorReason(in: data, wire: .openAIResponses) { return .failure(failure) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String
        else { return .failure(.failed) }
        return heard(text)
    }

    /// ChatGPT answers silence with nothing or with a lone period.
    static func heard(_ text: String) -> Result<String, KeyboardServiceFailure> {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return .failure(.nothingHeard) }
        return .success(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Request bodies

    /// ChatGPT finds the model and the language itself.
    private static func writeChatGPTBody(recording: URL, to file: URL) throws -> String {
        guard let filled = try KeyboardWAVRecorder.filledToOneSecond(recording) else {
            return try writeFormBody(recording: recording, fields: [:], filename: "audio.wav", to: file)
        }
        // Has the name of `file`, so `KeyboardUploadCopy` finds it as well when it is left behind.
        let copy = file.appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: copy) }
        try filled.write(to: copy)
        return try writeFormBody(recording: copy, fields: [:], filename: "audio.wav", to: file)
    }

    private static func writeFormBody(
        recording: URL,
        fields: [String: String],
        filename: String = "recording.wav",
        to file: URL,
    ) throws -> String {
        let boundary = "FlowDown-\(UUID().uuidString)"
        let fields = fields.sorted { $0.key < $1.key }.map { name, value in
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }.joined()
        let head = fields + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: audio/wav\r\n\r\n"
        try write(head: head, recording: recording, tail: "\r\n--\(boundary)--\r\n", to: file) { $0 }
        return "multipart/form-data; boundary=\(boundary)"
    }

    /// Reads and writes in pieces.
    private static func write(head: String, recording: URL, tail: String, to file: URL, encode: (Data) -> Data) throws {
        let source = try FileHandle(forReadingFrom: recording)
        defer { try? source.close() }
        try Data(head.utf8).write(to: file)
        let target = try FileHandle(forWritingTo: file)
        defer { try? target.close() }
        try target.seekToEnd()
        while try autoreleasepool(invoking: {
            guard let piece = try source.read(upToCount: 3 * 65536), !piece.isEmpty else { return false }
            try target.write(contentsOf: encode(piece))
            return true
        }) {}
        try target.write(contentsOf: Data(tail.utf8))
    }
}
