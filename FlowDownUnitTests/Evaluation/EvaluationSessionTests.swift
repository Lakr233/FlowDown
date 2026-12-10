@testable import FlowDown
import Foundation
import os
import Testing

struct EvaluationSessionTests {
    private typealias EvalCase = EvaluationManifest.Suite.Case
    private typealias EvalSuite = EvaluationManifest.Suite

    private func makeCase(_ title: String, results: [EvalCase.Result] = []) -> EvalCase {
        EvalCase(title: title, content: [], verifier: [], results: results)
    }

    private func makeManifest(_ suites: [EvalSuite], title: String.LocalizationValue = "Manifest") -> EvaluationManifest {
        EvaluationManifest(title: title, description: "", suites: suites)
    }

    private func makeSession(
        _ manifests: [EvaluationManifest],
        excludedSuites: [EvalSuite.ID] = [],
        excludedCases: [EvalCase.ID] = [],
        shots: Int = 1,
    ) -> EvaluationSession {
        EvaluationSession(options: .init(
            modelIdentifier: "test-model", manifesets: manifests, excludedSuites: excludedSuites,
            excludedCases: excludedCases, options: .init(maxConcurrentRequests: 1, shots: shots),
        ))
    }

    @Test
    func manifestImport_decodesSingleAndListAndRejectsInvalid() throws {
        #expect(throws: DecodingError.self) {
            try EvaluationAssistantController.decodeImportedManifests(from: Data(#"{"title":"x"}"#.utf8))
        }
        let single = try JSONEncoder().encode(makeManifest([], title: "Imported"))
        #expect(try EvaluationAssistantController.decodeImportedManifests(from: single).count == 1)
        let list = try JSONEncoder().encode([makeManifest([], title: "First"), makeManifest([], title: "Second")])
        #expect(try EvaluationAssistantController.decodeImportedManifests(from: list).count == 2)
    }

    @Test
    func evaluationSession_copiesCasesIndependentlyAndClearsImportedResults() throws {
        let options = EvaluationOptions(modelIdentifier: "test-model")
        let first = EvaluationSession(options: options)
        let firstCase = try #require(first.allCases.first)
        firstCase.results.append(.init(outcome: .pass))

        let second = EvaluationSession(options: options)
        let secondCase = try #require(second.allCases.first)
        let sourceCase = try #require(options.manifesets.first?.suites.first?.cases.first)
        #expect(second.allCases.allSatisfy { $0.results.isEmpty } && sourceCase.results.isEmpty)
        #expect(firstCase !== secondCase && firstCase.id == secondCase.id && secondCase.id == sourceCase.id)
        #expect(firstCase.content.count == secondCase.content.count && secondCase.content == sourceCase.content)

        let imported = makeCase("A", results: [.init(outcome: .fail)])
        let importedSession = EvaluationSession(options: .init(
            modelIdentifier: "test-model", manifesets: [makeManifest([EvalSuite(title: "Suite", description: "", cases: [imported])])],
        ))
        let sessionCase = try #require(importedSession.allCases.first)
        #expect(sessionCase.results.isEmpty && sessionCase.id == imported.id && imported.results.count == 1)
    }

    @Test
    func evaluationSession_exclusionsFilterSuitesCasesAndEmptyManifests() {
        let (caseA, caseB, caseC) = (makeCase("A"), makeCase("B"), makeCase("C"))
        let suite1 = EvalSuite(title: "Suite 1", description: "", cases: [caseA, caseB])
        let suite2 = EvalSuite(title: "Suite 2", description: "", cases: [caseC])
        let twoSuite = makeManifest([suite1, suite2])
        let oneSuite = makeManifest([suite1])

        let suiteExcluded = makeSession([twoSuite], excludedSuites: [suite2.id])
        #expect(suiteExcluded.manifests.count == 1 && suiteExcluded.manifests.first?.suites.map(\.id) == [suite1.id])

        let caseExcluded = makeSession([oneSuite], excludedCases: [caseB.id])
        #expect(caseExcluded.manifests.count == 1 && caseExcluded.manifests.first?.suites.count == 1)
        #expect(caseExcluded.manifests.first?.suites.first?.cases.map(\.id) == [caseA.id])

        #expect(makeSession([oneSuite], excludedCases: [caseA.id, caseB.id]).manifests.isEmpty)
        #expect(makeSession([makeManifest([suite2])], excludedSuites: [suite2.id]).manifests.isEmpty)

        let combined = makeSession([twoSuite], excludedSuites: [suite2.id], excludedCases: [caseB.id])
        #expect(combined.manifests.count == 1 && combined.manifests.first?.suites.map(\.id) == [suite1.id])
        #expect(combined.manifests.first?.suites.first?.cases.map(\.id) == [caseA.id])
    }

    @Test
    func evaluationRun_stopDuringAttempt_leavesCasePendingWithoutRetrying() async throws {
        let session = makeSession([makeManifest([EvalSuite(title: "Suite", description: "", cases: [makeCase("A")])])], shots: 2)
        let caseItem = try #require(session.allCases.first)
        let shotCount = OSAllocatedUnfairLock(initialState: 0)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let released = OSAllocatedUnfairLock(initialState: false)
        session.singleShotOverride = { _ in
            shotCount.withLock { $0 += 1 }
            entered.withLock { $0 = true }
            while !released.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            return .fail
        }

        session.resume()
        #expect(await FlowDownTestContext.waitUntil { entered.withLock { $0 } })
        session.stopAndDispose(save: false)
        released.withLock { $0 = true }

        #expect(await FlowDownTestContext.waitUntil { caseItem.results.last?.outcome != .processing })
        #expect(shotCount.withLock { $0 } == 1 && caseItem.results.last?.outcome == .notDetermined)
        await removeSavedSession(session)
    }

    @Test
    func evaluationRun_reRunDuringActiveRun_evaluatesCaseBeforeFinishing() async throws {
        let session = makeSession([makeManifest([EvalSuite(title: "Suite", description: "", cases: [makeCase("A"), makeCase("B")])])])
        let cases = session.allCases
        try #require(cases.count == 2)
        let (caseA, caseB) = (cases[0], cases[1])
        let shotCounts = OSAllocatedUnfairLock(initialState: [String: Int]())
        let releaseB = OSAllocatedUnfairLock(initialState: false)
        session.singleShotOverride = { caseItem in
            shotCounts.withLock { $0[caseItem.title, default: 0] += 1 }
            guard caseItem.title == "B" else { return .fail }
            while !releaseB.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            return .pass
        }

        session.resume()
        #expect(await FlowDownTestContext.waitUntil { caseA.results.last?.outcome == .fail && shotCounts.withLock { $0["B"] } == 1 })
        let resultA = try #require(caseA.results.last)
        resultA.outcome = .notDetermined
        session.resume()
        releaseB.withLock { $0 = true }

        #expect(await FlowDownTestContext.waitUntil { !session.isRunning })
        #expect(shotCounts.withLock { $0["A"] } == 2 && caseA.results.last?.outcome == .fail)
        #expect(caseB.results.last?.outcome == .pass && session.isCompleted)
        await removeSavedSession(session)
    }

    private func removeSavedSession(_ session: EvaluationSession) async {
        // Wait for the debounced save to finish before removing the persisted file.
        try? await Task.sleep(for: .seconds(1))
        try? EvaluationSessionManager.shared.delete(id: session.id)
    }
}
