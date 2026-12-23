import Combine
import Foundation

/// "Delete Old Data" of the migration page. It goes on when that page is closed, and the next one shows what came of it.
@MainActor
final class OldDataDeletionRun {
    static let shared = OldDataDeletionRun()

    enum Phase {
        case none
        case running
        case done
        case failed(any Error)
    }

    /// `done` and `failed` until a page has shown them.
    let phase = CurrentValueSubject<Phase, Never>(.none)
    /// Whether the last one failed, also after a page has said so.
    private(set) var hasFailed = false

    var isRunning: Bool { if case .running = phase.value { true } else { false } }

    private init() {}

    /// What came of the last one is out of date: it is tried again elsewhere.
    func forgetResult() {
        guard !isRunning else { return }
        hasFailed = false
        phase.send(.none)
    }

    /// Nil while one runs.
    @discardableResult
    func start(_ delete: @escaping () async throws -> Void) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        hasFailed = false
        phase.send(.running)
        return Task {
            do {
                try await delete()
                phase.send(.done)
            } catch {
                hasFailed = true
                phase.send(.failed(error))
            }
        }
    }
}
