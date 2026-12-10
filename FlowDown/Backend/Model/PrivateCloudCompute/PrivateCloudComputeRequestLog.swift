import ChatClientKit
import Foundation
import FoundationModels

final class PrivateCloudComputeRequestLog: Sendable {
    static let waitingInterval: Duration = .seconds(15)
    static let snapshotLogStride = 100
    private static let logFileID = "PrivateCloudComputeModel"
    enum Level: Sendable { case info, error }

    let id: String
    private let write: @Sendable (Level, String) -> Void

    init(id: String = String(UUID().uuidString.prefix(8)), write: @escaping @Sendable (Level, String) -> Void = { PrivateCloudComputeRequestLog.writeToAppLog($0, $1) }) {
        self.id = id
        self.write = write
    }

    static func writeToAppLog(_ level: Level, _ message: String) {
        switch level {
        case .info: Logger.model.infoFile(message, fileID: logFileID)
        case .error: Logger.model.errorFile(message, fileID: logFileID)
        }
    }

    func info(_ message: String) { write(.info, "[PCC \(id)] \(message)") }
    func error(_ message: String) { write(.error, "[PCC \(id)] \(message)") }

    static func stateDescription() -> String {
        var parts = ["entitlement=\(PrivateCloudComputeEntitlement.diagnosticDescription)", "availability=\(PrivateCloudComputeCenter.shared.availabilityState)"]
        #if compiler(>=6.4)
            if #available(iOS 27.0, macCatalyst 27.0, *) {
                let model = PrivateCloudComputeModel.shared.languageModel
                parts.append(contentsOf: ["frameworkAvailability=\(model.availability)", "quota=\(quotaDescription(model.quotaUsage))"])
            }
        #endif
        if #available(iOS 26.0, macCatalyst 26.0, *) { parts.append("onDeviceAvailability=\(SystemLanguageModel.default.availability)") }
        #if DEBUG
            if let fixture = PrivateCloudComputeFixture.current { parts.append("fixture=\(fixture.rawValue)") }
            parts.append("build=debug")
        #else
            parts.append("build=release")
        #endif
        #if targetEnvironment(macCatalyst)
            parts.append("platform=macCatalyst")
        #else
            parts.append("platform=iOS")
        #endif
        parts.append(contentsOf: ["os=\(ProcessInfo.processInfo.operatingSystemVersionString)", "sdkCompiledIn=\(PrivateCloudComputeIdentity.isCompiledIn)"])
        return parts.joined(separator: ", ")
    }

    #if compiler(>=6.4)
        @available(iOS 27.0, macCatalyst 27.0, *)
        static func quotaDescription(_ usage: PrivateCloudComputeLanguageModel.QuotaUsage) -> String {
            var status = usage.isLimitReached ? "limitReached" : "belowLimit"
            if case let .belowLimit(info) = usage.status, info.isApproachingLimit { status += "(approaching)" }
            let reset = usage.resetDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
            return "\(status) isLimitReached=\(usage.isLimitReached) resetDate=\(reset) limitIncreaseSuggestion=\(usage.limitIncreaseSuggestion == nil ? "no" : "yes")"
        }
    #endif

    static func describe(_ error: any Error) -> String {
        var parts = ["\(type(of: error))", String(reflecting: error).replacingOccurrences(of: "\n", with: " ")]
        appendNSErrorDetail(error as NSError, to: &parts, depth: 0)
        if let failure = PrivateCloudComputeCenter.shared.failure(from: error) { parts.append("mapped=\(failure)") }
        return parts.joined(separator: " | ")
    }

    private static func appendNSErrorDetail(_ error: NSError, to parts: inout [String], depth: Int) {
        parts.append("\(String(repeating: ">", count: depth))domain=\(error.domain) code=\(error.code) description=\(error.localizedDescription)")
        guard depth < 4 else { return }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { appendNSErrorDetail(underlying, to: &parts, depth: depth + 1) }
        for underlying in (error.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError]) ?? [] { appendNSErrorDetail(underlying, to: &parts, depth: depth + 1) }
    }

    func record(_ event: PrivateCloudComputeStreamEvent) {
        switch event {
        case let .sessionCreated(history, tools, instructionsLength, promptLength, reasoningDepth):
            info("session created: history=\(history) tools=\(tools) instructionsChars=\(instructionsLength) promptChars=\(promptLength) reasoning=\(reasoningDepth?.rawValue ?? "default")")
        case .requestSent: info("streamResponse called, waiting for the first snapshot")
        case let .snapshot(index, contentLength, reasoningLength, transcriptEntries):
            if index == 1 || index % Self.snapshotLogStride == 0 {
                info("snapshot #\(index): contentChars=\(contentLength) reasoningChars=\(reasoningLength) transcriptEntries=\(transcriptEntries)")
            }
        case let .snapshotRewritten(field, previousLength, newLength):
            error("snapshot rewrote earlier \(field.rawValue) (\(previousLength) → \(newLength) chars); the changed part was not forwarded")
        case let .toolCallCaptured(name): info("tool call captured: \(name)")
        case let .finished(snapshots, contentLength, reasoningLength): info("framework stream finished: snapshots=\(snapshots) contentChars=\(contentLength) reasoningChars=\(reasoningLength)")
        case let .cancelled(snapshots): info("framework stream cancelled after \(snapshots) snapshots")
        case let .failed(snapshots, failure): error("framework stream threw after \(snapshots) snapshots: \(Self.describe(failure))")
        }
    }
}

final class PrivateCloudComputeLoggingChatService: ChatService {
    let inner: any ChatService
    let log: PrivateCloudComputeRequestLog
    var errorCollector: ErrorCollector { inner.errorCollector }

    init(inner: any ChatService, log: PrivateCloudComputeRequestLog) {
        self.inner = inner
        self.log = log
    }

    struct Counts {
        var reasoningChunks = 0, reasoningChars = 0, textChunks = 0, textChars = 0, toolCalls = 0, images = 0
        var isEmpty: Bool { reasoningChunks == 0 && textChunks == 0 && toolCalls == 0 && images == 0 }
        var summary: String { "reasoningChunks=\(reasoningChunks) (\(reasoningChars) chars) textChunks=\(textChunks) (\(textChars) chars) toolCalls=\(toolCalls) images=\(images)" }

        mutating func add(_ chunk: ChatResponseChunk) {
            switch chunk {
            case let .reasoning(v):
                reasoningChunks += 1
                reasoningChars += v.count
            case let .text(v):
                textChunks += 1
                textChars += v.count
            case .tool: toolCalls += 1
            case .image: images += 1
            }
        }
    }

    static func kind(of chunk: ChatResponseChunk) -> String {
        switch chunk {
        case .reasoning: "reasoning"
        case .text: "text"
        case .tool: "tool"
        case .image: "image"
        }
    }

    func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        let log = log
        let started = ContinuousClock.now
        log.info("request start: model=\(PrivateCloudComputeCenter.modelIdentifier) messages=\(body.messages.count) tools=\(body.tools?.count ?? 0) maxCompletionTokens=\(body.maxCompletionTokens.map(String.init) ?? "nil"); \(PrivateCloudComputeRequestLog.stateDescription())")

        let sequence: AnyAsyncSequence<ChatResponseChunk>
        do { sequence = try await inner.streamingChat(body: body) } catch {
            log.error("request failed before streaming: \(PrivateCloudComputeRequestLog.describe(error))")
            throw error
        }

        return AnyAsyncSequence(AsyncThrowingStream { continuation in
            let task = Task {
                var counts = Counts()
                let waiting = Task {
                    var waited: Duration = .zero
                    while !Task.isCancelled {
                        try? await Task.sleep(for: PrivateCloudComputeRequestLog.waitingInterval)
                        guard !Task.isCancelled else { return }
                        waited += PrivateCloudComputeRequestLog.waitingInterval
                        log.info("still waiting for the first chunk after \(waited.components.seconds)s")
                    }
                }
                defer { waiting.cancel() }
                do {
                    for try await chunk in sequence {
                        if counts.isEmpty {
                            waiting.cancel()
                            log.info("first chunk (\(Self.kind(of: chunk))) after \(ContinuousClock.now - started)")
                        }
                        counts.add(chunk)
                        continuation.yield(chunk)
                    }
                    let elapsed = ContinuousClock.now - started
                    if counts.isEmpty { log.error("request finished without any output after \(elapsed)") } else { log.info("request finished after \(elapsed): \(counts.summary)") }
                    continuation.finish()
                } catch {
                    let elapsed = ContinuousClock.now - started
                    if error is CancellationError || Task.isCancelled { log.info("request cancelled after \(elapsed): \(counts.summary)") }
                    else { log.error("request failed after \(elapsed): \(PrivateCloudComputeRequestLog.describe(error)); \(counts.summary)") }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason { log.info("consumer stopped the request") }
                task.cancel()
            }
        })
    }
}
