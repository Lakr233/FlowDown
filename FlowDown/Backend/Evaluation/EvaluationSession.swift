import ChatClientKit
import Foundation
import os

class EvaluationSession: Codable, @unchecked Sendable {
    let id: UUID
    let createdAt: Date
    let modelIdentifier: ModelManager.ModelIdentifier
    let manifests: [EvaluationManifest]
    let maxConcurrentRequests: Int
    let shots: Int

    /// Stands in for live inference on each attempt so tests can drive a run without a model.
    var singleShotOverride: ((EvaluationManifest.Suite.Case) async -> EvaluationManifest.Suite.Case.Result.Outcome)?

    private let taskLock = OSAllocatedUnfairLock()
    private var runningTask: Task<Void, Never>?
    private let persistenceQueue = DispatchQueue(label: "FlowDown.EvaluationSession.persistence")
    private var pendingSaveWorkItem: DispatchWorkItem?
    private var lastSaveTime: Date = .distantPast
    private let saveDebounceInterval: TimeInterval = 0.75

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, modelIdentifier, manifests, maxConcurrentRequests, shots
    }

    init(options: EvaluationOptions) {
        id = .init()
        createdAt = .init()
        modelIdentifier = options.modelIdentifier
        manifests = EvaluationSession.detachedCopy(of: options.createFinalManifest())
        maxConcurrentRequests = options.options.maxConcurrentRequests
        shots = options.options.shots
    }

    var isRunning: Bool { taskLock.withLock { runningTask != nil } }
    var allCases: [EvaluationManifest.Suite.Case] { manifests.flatMap(\.suites).flatMap(\.cases) }

    var isCompleted: Bool {
        allCases.allSatisfy {
            let outcome = $0.results.last?.outcome ?? .notDetermined
            return outcome != .notDetermined && outcome != .processing
        }
    }

    func stopAndDispose(save: Bool = true) {
        let task = taskLock.withLock { () -> Task<Void, Never>? in
            let current = runningTask
            runningTask = nil
            return current
        }
        task?.cancel()
        cancelPendingSave()
        if save { _ = try? EvaluationSessionManager.shared.save(self) }
    }

    func resume() {
        taskLock.withLock {
            guard runningTask == nil else { return }
            runningTask = Task { [weak self] in await self?.startEvaluation() }
        }
    }

    func verify(response: ChatResponse, verifiers: [EvaluationManifest.Suite.Case.Verifier]) -> EvaluationManifest.Suite.Case.Result.Outcome {
        guard verifiers.allSatisfy({ matches($0, response: response) }) else { return .fail }
        return verifiers.contains(.open) ? .awaitingJudging : .pass
    }
}

private extension EvaluationSession {
    /// Copies through Codable so each session owns distinct `Case` instances with clean results
    /// without re-running `Case.init`'s bundled instruction prepend.
    static func detachedCopy(of manifests: [EvaluationManifest]) -> [EvaluationManifest] {
        do {
            let copies = try JSONDecoder().decode([EvaluationManifest].self, from: JSONEncoder().encode(manifests))
            copies.flatMap(\.suites).flatMap(\.cases).forEach { $0.results = [] }
            return copies
        } catch {
            assertionFailure("failed to copy evaluation manifests: \(error)")
            return manifests
        }
    }

    func scheduleSave() {
        persistenceQueue.async { [weak self] in
            guard let self else { return }
            pendingSaveWorkItem?.cancel()
            let saveNow = { [weak self] in
                guard let self else { return }
                lastSaveTime = Date()
                pendingSaveWorkItem = nil
                _ = try? EvaluationSessionManager.shared.save(self)
            }
            if Date().timeIntervalSince(lastSaveTime) >= saveDebounceInterval {
                saveNow()
                return
            }
            let item = DispatchWorkItem(block: saveNow)
            pendingSaveWorkItem = item
            persistenceQueue.asyncAfter(deadline: .now() + saveDebounceInterval, execute: item)
        }
    }

    func cancelPendingSave() {
        persistenceQueue.async { [weak self] in
            self?.pendingSaveWorkItem?.cancel()
            self?.pendingSaveWorkItem = nil
        }
    }

    func startEvaluation() async {
        // Re-collect until no `.notDetermined` cases remain so a re-run requested mid-flight executes.
        repeat {
            var casesToRun: [EvaluationManifest.Suite.Case] = []
            for caseItem in allCases {
                let outcome = caseItem.results.last?.outcome ?? .notDetermined
                guard outcome == .processing || outcome == .notDetermined else { continue }
                if let last = caseItem.results.last {
                    last.outcome = .notDetermined
                } else {
                    caseItem.results.append(.init(outcome: .notDetermined))
                }
                casesToRun.append(caseItem)
            }

            scheduleSave()

            await withTaskGroup(of: Void.self) { group in
                var iterator = casesToRun.makeIterator()
                func enqueueNext(into group: inout TaskGroup<Void>) {
                    guard !Task.isCancelled, let next = iterator.next() else { return }
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        await self.evaluate(next)
                    }
                }
                for _ in 0 ..< max(1, min(maxConcurrentRequests, casesToRun.count)) { enqueueNext(into: &group) }
                while await group.next() != nil {
                    if Task.isCancelled { return }
                    enqueueNext(into: &group)
                }
            }
        } while !Task.isCancelled && allCases.contains { ($0.results.last?.outcome ?? .notDetermined) == .notDetermined }

        let id = id
        logger.info("Evaluation session \(id) \(Task.isCancelled ? "stopped" : "completed")")
        cancelPendingSave()
        _ = try? EvaluationSessionManager.shared.save(self)

        await MainActor.run {
            self.taskLock.withLock { self.runningTask = nil }
            NotificationCenter.default.post(name: .evaluationSessionDidUpdate, object: self)
        }
    }

    func evaluate(_ caseItem: EvaluationManifest.Suite.Case) async {
        updateResult(for: caseItem, outcome: .processing)
        for attempt in 0 ..< shots where !Task.isCancelled {
            let outcome = await performSingleShot(caseItem)
            if Task.isCancelled {
                updateResult(for: caseItem, outcome: .notDetermined)
                return
            }
            switch outcome {
            case .pass, .awaitingJudging: updateResult(for: caseItem, outcome: outcome)
            case .fail where attempt + 1 >= shots: updateResult(for: caseItem, outcome: .fail)
            default: break
            }
            DispatchQueue.main.async { NotificationCenter.default.post(name: .evaluationSessionDidUpdate, object: self) }
            if outcome == .pass || outcome == .awaitingJudging { return }
        }
    }

    func updateResult(for caseItem: EvaluationManifest.Suite.Case, outcome: EvaluationManifest.Suite.Case.Result.Outcome) {
        guard let result = caseItem.results.last else { return }
        result.outcome = outcome
        scheduleSave()
    }

    func performSingleShot(_ caseItem: EvaluationManifest.Suite.Case) async -> EvaluationManifest.Suite.Case.Result.Outcome {
        if let singleShotOverride { return await singleShotOverride(caseItem) }

        var messages: [ChatRequestBody.Message] = []
        var tools: [ChatRequestBody.Tool] = []
        for content in caseItem.content {
            switch content.type {
            case .instruct: if let text = content.textRepresentation { messages.append(.system(content: .text(text))) }
            case .request: if let text = content.textRepresentation { messages.append(.user(content: .text(text))) }
            case .reasoning: if let text = content.textRepresentation { messages.append(.assistant(content: nil, toolCalls: nil, reasoning: text)) }
            case .reply: if let text = content.textRepresentation { messages.append(.assistant(content: .text(text), toolCalls: nil, reasoning: nil)) }
            case .toolDefinition:
                if let rep = content.toolRepresentation {
                    tools.append(.function(name: rep.name, description: rep.description, parameters: rep.requestParameters, strict: false))
                }
            case .toolRequest, .toolResponse: break
            }
        }

        do {
            let response = try await ModelManager.shared.infer(with: modelIdentifier, input: messages, tools: tools.isEmpty ? nil : tools)
            // A cancelled stream ends without throwing, so the response may be cut off.
            if Task.isCancelled { return .notDetermined }

            if let result = caseItem.results.last {
                var output: [EvaluationManifest.Suite.Case.Content] = []
                if !response.reasoning.isEmpty { output.append(.init(type: .reasoning, textRepresentation: response.reasoning)) }
                if !response.text.isEmpty { output.append(.init(type: .reply, textRepresentation: response.text)) }
                for toolCall in response.tools {
                    let params = toolCall.args.data(using: .utf8).flatMap { try? JSONDecoder().decode([String: AnyCodingValue].self, from: $0) } ?? [:]
                    let rep = EvaluationManifest.Suite.Case.ToolRepresentation(name: toolCall.name, description: "", parameters: params)
                    output.append(.init(type: .toolRequest, textRepresentation: toolCall.args, toolRepresentation: rep))
                }
                result.output = output
                scheduleSave()
            }
            return verify(response: response, verifiers: caseItem.verifier)
        } catch {
            return .fail
        }
    }

    func matches(_ verifier: EvaluationManifest.Suite.Case.Verifier, response: ChatResponse) -> Bool {
        switch verifier {
        case .open: true
        case let .match(pattern): response.text.trimmingCharacters(in: .whitespacesAndNewlines) == pattern
        case let .matchCaseInsensitive(pattern): response.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == pattern.lowercased()
        case let .contains(pattern): response.text.contains(pattern)
        case let .containsCaseInsensitive(pattern): response.text.lowercased().contains(pattern.lowercased())
        case let .toolCalled(name): response.tools.contains { $0.name == name }
        case let .matchRegularExpression(pattern):
            (try? NSRegularExpression(pattern: pattern)).flatMap {
                $0.firstMatch(in: response.text, range: NSRange(location: 0, length: response.text.utf16.count))
            } != nil
        case let .tool(parameter, value):
            response.tools.contains {
                guard let data = $0.args.data(using: .utf8),
                      let args = try? JSONDecoder().decode([String: AnyCodingValue].self, from: data),
                      let paramValue = args[parameter]
                else { return false }
                return toolArgument(paramValue, matches: value)
            }
        }
    }

    /// Compares tool-call arguments structurally, allowing integer/double equivalence
    /// and stringified scalars since models often quote numbers and booleans.
    func toolArgument(_ lhs: AnyCodingValue, matches rhs: AnyCodingValue) -> Bool {
        switch (lhs, rhs) {
        case let (.string(a), .string(b)): a == b
        case let (.string(text), scalar), let (scalar, .string(text)): toolArgumentText(scalar) == text
        case let (.int(a), .double(b)), let (.double(b), .int(a)): Double(a) == b
        case let (.array(a), .array(b)): a.count == b.count && zip(a, b).allSatisfy { toolArgument($0, matches: $1) }
        case let (.object(a), .object(b)): a.count == b.count && a.allSatisfy { key, val in b[key].map { toolArgument(val, matches: $0) } ?? false }
        default: lhs == rhs
        }
    }

    func toolArgumentText(_ value: AnyCodingValue) -> String? {
        switch value {
        case .null: "null"
        case let .bool(bool): String(bool)
        case let .int(int): String(int)
        case let .double(double): Int(exactly: double).map { String($0) } ?? String(double)
        case .string, .array, .object: nil
        }
    }
}

extension Notification.Name {
    static let evaluationSessionDidUpdate = Notification.Name("evaluationSessionDidUpdate")
}
