import CoreLocation
@testable import FlowDown
import Foundation
import Testing

@MainActor
struct LocationToolTests {
    /// Location access is allowed, and nothing is found until the test says so.
    private final class SilentLocationManager: CLLocationManager {
        private(set) var lookups = 0
        override var authorizationStatus: CLAuthorizationStatus { .authorizedWhenInUse }
        override var location: CLLocation? { nil }
        override func requestLocation() { lookups += 1 }
    }

    @MainActor
    private final class Lookups {
        let tool = MTLocationTool()
        private(set) var managers: [SilentLocationManager] = []
        private(set) var answers: [String: String] = [:]

        init() {
            tool.makeLocationManager = { [unowned self] in
                let manager = SilentLocationManager()
                managers.append(manager)
                return manager
            }
        }

        var lookups: Int { managers.reduce(0) { $0 + $1.lookups } }

        /// Returns once the request is in line.
        func ask(_ name: String) async {
            Task { @MainActor in
                do { answers[name] = try await tool.requestLocation(locale: .current) } catch { answers[name] = "failed" }
            }
            await AppDataArea.mainTurns()
        }
    }

    @Test(arguments: [true, false])
    func `two conversations that ask for the location at once both get the one answer`(isFound: Bool) async throws {
        let asked = Lookups()
        await asked.ask("A")
        await asked.ask("B")
        #expect(asked.answers.isEmpty)
        #expect(asked.lookups == 1, "asked for the location \(asked.lookups) times")

        asked.tool.finish(with: isFound ? .success("Here") : .failure(ModelToolError.failure("Nowhere")))
        try? await ConvTest.waitUntil { asked.answers.count == 2 }
        let answer = isFound ? "Here" : "failed"
        #expect(asked.answers == ["A": answer, "B": answer], "answered: \(asked.answers)")
    }

    @Test
    func `the location is looked up again for a request after the answer`() async throws {
        let asked = Lookups()
        await asked.ask("A")
        asked.tool.finish(with: .success("Here"))
        try await ConvTest.waitUntil { asked.answers["A"] == "Here" }
        await asked.ask("B")
        #expect(asked.lookups == 2)
        asked.tool.finish(with: .success("There"))
        try await ConvTest.waitUntil { asked.answers["B"] == "There" }
        #expect(asked.answers == ["A": "Here", "B": "There"])
    }
}
