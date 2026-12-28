import Foundation

protocol KeyboardTranscribing: Sendable {
    /// The words exactly as they were said. The recording stays where it is.
    func transcribe(_ recording: URL, using account: KeyboardSubscriptionAccount) async -> Result<String, KeyboardServiceFailure>
}

/// Sends a finished recording to a service that turns it into text. The request is prepared in a file and uploaded
/// from there, so the length of the recording does not decide how much memory the keyboard needs.
final class KeyboardTranscriptionService: KeyboardTranscribing, @unchecked Sendable {
    typealias Uploader = @Sendable (URLRequest, URL) async throws -> (Data, HTTPURLResponse)

    static let timeoutSeconds: TimeInterval = 45
    static let openRouterModel = "openai/gpt-transcribe"
    static let googlePrompt =
        "Transcribe the audio verbatim in the language or languages spoken. Keep every word, including mixed languages. Add punctuation only. Do not translate, summarize, rephrase, or answer. Output only the transcript. If there is no speech, output nothing."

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
        guard account.provider.canTranscribe else { return .failure(.failed) }
        let body = temporaryDirectory.appendingPathComponent("transcription-\(UUID().uuidString)", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: body) }
        let contentType: String
        let plan = KeyboardModelRouter.selectPlan(for: account)
        do {
            contentType = switch account.provider {
            case .googleAIUltra: try Self.writeGoogleBody(recording: recording, plan: plan, to: body)
            default: try Self.writeFormBody(recording: recording, model: Self.openRouterModel, to: body)
            }
        } catch {
            return .failure(.failed)
        }

        return await request.run(account: account) { [uploader] credential, remaining in
            guard let token = credential.tokens?.access, !token.isEmpty else { return .failure(.signInExpired) }
            var request = URLRequest(url: Self.endpoint(for: account, plan: plan, credential: credential))
            request.httpMethod = "POST"
            request.timeoutInterval = remaining
            for (key, value) in KeyboardTextActionService.providerHeaders(for: plan, account: account, credential: credential, token: token) {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            do {
                let (data, http) = try await uploader(request, body)
                guard (200 ..< 300).contains(http.statusCode) else {
                    return .failure(KeyboardTextActionService.classify(statusCode: http.statusCode))
                }
                return Self.transcript(in: data, wire: plan.wireProtocol)
            } catch {
                return .failure(KeyboardTextActionService.classify(error: error))
            }
        }
    }

    private static func endpoint(
        for account: KeyboardSubscriptionAccount,
        plan: KeyboardExecutionPlan,
        credential: KeyboardStoredCredential,
    ) -> URL {
        account.provider == .openRouter
            ? URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
            : KeyboardTextActionService.endpointURL(for: plan, account: account, credential: credential)
    }

    private static func transcript(in data: Data, wire: KeyboardExecutionPlan.WireProtocol) -> Result<String, KeyboardServiceFailure> {
        if let failure = KeyboardTextActionService.embeddedErrorReason(in: data, wire: wire) { return .failure(failure) }
        if wire == .googleInteractions {
            if let text = KeyboardTextActionService.extractText(from: data, wire: wire) { return heard(text) }
            // Only an answer that is complete and has no words means silence, which deletes the recording.
            return .failure(data.range(of: Data("interaction.complete".utf8)) == nil ? .failed : .nothingHeard)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String
        else { return .failure(.failed) }
        return heard(text)
    }

    /// Services answer silence with nothing or with a lone period.
    static func heard(_ text: String) -> Result<String, KeyboardServiceFailure> {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return .failure(.nothingHeard) }
        return .success(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Request bodies

    private static func writeFormBody(recording: URL, model: String, to file: URL) throws -> String {
        let boundary = "FlowDown-\(UUID().uuidString)"
        let fields = ["model": model, "response_format": "json"].sorted { $0.key < $1.key }.map { name, value in
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }.joined()
        let head = fields + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        try write(head: head, recording: recording, tail: "\r\n--\(boundary)--\r\n", to: file) { $0 }
        return "multipart/form-data; boundary=\(boundary)"
    }

    private static func writeGoogleBody(recording: URL, plan: KeyboardExecutionPlan, to file: URL) throws -> String {
        let placeholder = "RECORDING"
        var generation: [String: Any] = ["max_output_tokens": 8192]
        if plan.lowReasoningEffort, let level = KeyboardModelRouter.googleThinkingLevel(for: plan.modelIdentifier) {
            generation["thinking_level"] = level
        }
        let payload: [String: Any] = [
            "model": plan.modelIdentifier,
            "store": false,
            "stream": true,
            "system_instruction": googlePrompt,
            "input": [
                ["type": "user_input", "content": [["type": "audio", "mime_type": "audio/wav", "data": placeholder]]],
            ],
            "generation_config": generation,
        ]
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let parts = String(decoding: json, as: UTF8.self).components(separatedBy: placeholder)
        guard parts.count == 2 else { throw CocoaError(.fileWriteUnknown) }
        try write(head: parts[0], recording: recording, tail: parts[1], to: file) { $0.base64EncodedData() }
        return "application/json"
    }

    /// Reads and writes in pieces. Their size is a multiple of three, so the Base64 of the pieces is the Base64 of the whole.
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
