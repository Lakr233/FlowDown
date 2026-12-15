import Foundation
import Testing

/// App-wide state some suites change while they run: the cloud model list, `ModelManager.includeDynamicSystemInfo`,
/// `chatServiceFactory`, `privateCloudComputeEnabled` and `appleIntelligenceEnabled`, the stored default models,
/// `ModelToolsManager.toolSetProvider`, which tools are turned on, `ModelToolAuthorization.requiresConfirmation`, and
/// `MCPService.shared` (its servers, enabled store, connection factory and OAuth manager). The seed generation
/// (`FDSeedPipeline`, run by `FDSeedGenerated` and `FDConvSeedTests`) sets most of them, the tool and MCP tests turn
/// tools and servers on and off, and the request parity tests drive conversation sessions that read them.
///
/// A test of a suite marked `.globalAppState` starts only when no other such test is running, and the others wait. The
/// test plan already runs one test at a time (`parallelizable: false` in FlowDownUnitTests.xctestplan and the schemes);
/// the gate keeps these suites apart even if that changes, or if they are run in parallel from the command line.
/// Suites that only read the state and are not listed rely on the plan.
///
/// The gate is not reentrant: `enter` while holding it waits for the holder, that is for itself, forever. A test behind
/// the gate must not enter it again, neither directly nor by running another gated test, and every `enter` needs exactly
/// one `leave` on every path, errors and cancellation included.
actor GlobalAppStateGate {
    static let shared = GlobalAppStateGate()

    /// The test running behind the gate.
    private(set) var holder: String?
    private var waiting: [(name: String, continuation: CheckedContinuation<Void, Never>)] = []
    /// Tests that had to wait for another one: 0 while the plan runs one test at a time.
    private(set) var waits = 0

    var waitingCount: Int { waiting.count }
    var waitingNames: [String] { waiting.map { $0.name } }

    func enter(_ name: String) async {
        guard holder != nil else {
            holder = name
            return
        }
        waits += 1
        await withCheckedContinuation { continuation in
            waiting.append((name, continuation))
        }
    }

    /// Hands the gate to the test that has waited longest.
    func leave() {
        guard !waiting.isEmpty else {
            holder = nil
            return
        }
        let next = waiting.removeFirst()
        holder = next.name
        next.continuation.resume()
    }
}

/// See `GlobalAppStateGate`. Applied to a suite, every test case of the suite (nested suites included) runs behind the
/// gate, one case at a time; the suite itself does not hold it, so nothing waits on itself.
struct GlobalAppStateTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func scopeProvider(for _: Test, testCase: Test.Case?) -> Self? { testCase == nil ? nil : self }

    func provideScope(for test: Test, testCase _: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        let gate = GlobalAppStateGate.shared
        await gate.enter(String(describing: test.id))
        do {
            try await function()
        } catch {
            await gate.leave()
            throw error
        }
        await gate.leave()
    }
}

extension Trait where Self == GlobalAppStateTrait {
    /// The suite changes (or, for the seed and parity suites, depends on) app-wide state: none of its tests runs at the
    /// same time as a test of another such suite.
    static var globalAppState: Self { Self() }
}

@Suite(.globalAppState)
struct GlobalAppStateGateTests {
    actor Probe {
        private(set) var inside = 0
        private(set) var most = 0
        private(set) var order: [String] = []

        func begin(_ name: String) {
            inside += 1
            most = max(most, inside)
            order.append(name)
        }

        func end() { inside -= 1 }
    }

    @Test
    func `tests behind the gate run one at a time, in the order they came`() async throws {
        let gate = GlobalAppStateGate()
        let probe = Probe()
        await gate.enter("first")
        await probe.begin("first")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 1 ... 3 {
                group.addTask {
                    await gate.enter("test \(index)")
                    await probe.begin("test \(index)")
                    // Not `try`: a cancelled sleep must not skip `leave()`, or the tests behind this one wait forever.
                    // (`defer` cannot await, so the sleep's error is dropped instead.)
                    try? await Task.sleep(for: .milliseconds(5))
                    await probe.end()
                    await gate.leave()
                }
            }
            // The other three wait while the first holds the gate. A cancelled sleep only ends the wait early: the first
            // still leaves below, so the group always finishes.
            let deadline = ContinuousClock.now + .seconds(10)
            while await gate.waitingCount < 3, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1))
            }
            #expect(await gate.waitingCount == 3)
            #expect(await probe.inside == 1)
            let queued = await gate.waitingNames
            await probe.end()
            await gate.leave()
            try await group.waitForAll()
            #expect(await probe.order == ["first"] + queued, "the waiting tests run in the order they came")
        }
        #expect(await probe.most == 1, "never two tests behind the gate at once")
        #expect(await gate.waits == 3)
        #expect(await gate.holder == nil)
    }

    @Test
    func `a test of a gated suite holds the shared gate while it runs`() async throws {
        let current = try #require(Test.current)
        #expect(await GlobalAppStateGate.shared.holder == String(describing: current.id))
    }
}
