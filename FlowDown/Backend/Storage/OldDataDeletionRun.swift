import Combine
import Foundation

/// "Delete Old Data", of the migration page or on a page of its own. It goes on when that page is closed, and the next one
/// shows what came of it.
@MainActor
final class OldDataDeletionRun {
    static let shared = OldDataDeletionRun()

    enum Phase {
        case none
        case running
        case done
        case failed(any Error)
    }

    /// How far it is while it runs, or was when it failed.
    struct Progress: Equatable, Sendable {
        enum Step: Sendable {
            /// Everything in the old data is moved once more. Nothing is deleted yet.
            case checking
            /// What is on this device is deleted.
            case device
            /// Then what is in iCloud.
            case cloud
        }

        var step = Step.checking
        /// Of the old iCloud history, while it is checked.
        var itemsRead = 0
    }

    /// `failed` until a page has said so, `done` until that page was ended with its button.
    let phase = CurrentValueSubject<Phase, Never>(.none)
    let progress = CurrentValueSubject<Progress, Never>(Progress())
    /// The migration page does not show this one.
    private(set) var hasOwnPage = false
    private var delete: (() async throws -> Void)?
    /// Whether the last one failed, also after a page has said so.
    private(set) var hasFailed = false

    var isRunning: Bool { if case .running = phase.value { true } else { false } }
    var isChecking: Bool { isRunning && progress.value.step == .checking }
    /// Whether the page behind "Migrate Data" is about this, also when the old data is gone.
    var isOnPage: Bool {
        switch phase.value {
        case .running, .done: !hasOwnPage
        case .none, .failed: false
        }
    }

    private init() {}

    /// What came of the last one is out of date: it is tried again elsewhere.
    func forgetResult() {
        guard !isRunning else { return }
        hasFailed = false
        phase.send(.none)
    }

    /// The finishing button of the page.
    func endFinished() {
        if case .done = phase.value { phase.send(.none) }
    }

    /// Nil while one runs.
    @discardableResult
    func start(onOwnPage hasOwnPage: Bool = false, _ delete: @escaping () async throws -> Void) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        hasFailed = false
        self.hasOwnPage = hasOwnPage
        self.delete = delete
        progress.send(Progress())
        phase.send(.running)
        return Task {
            do {
                try await delete()
                self.delete = nil
                phase.send(.done)
            } catch {
                hasFailed = true
                phase.send(.failed(error))
            }
        }
    }

    /// The one that failed, once more.
    func startAgain() {
        guard let delete else { return }
        start(onOwnPage: hasOwnPage, delete)
    }
}
