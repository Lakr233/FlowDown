import Combine
import Foundation
import Storage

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
        /// Nobody is signed in to iCloud: nothing is deleted there.
        var isOnlyOnDevice = false
        /// The old database is another iCloud account's, and stays on this device.
        var isOnlyInICloud = false
        /// Everything was erased: the old iCloud history goes unread, and nothing is moved first.
        var isHistoryErased = false
    }

    /// What the question said.
    struct Asked: Equatable, Sendable {
        /// Only what is on this device, because nobody was signed in to iCloud: nothing else is deleted, whoever is signed in by now.
        var isOnlyForDevice = false
        /// The old database cannot be read: it goes all the same.
        var isDatabaseUnreadable = false
        /// The old database as it was when what 5.x wrote to it after everything was erased was counted: that goes, too.
        var writtenSinceErase: OldDatabaseFingerprint?
        /// Everything was erased: what other devices added to the old iCloud data since goes unread.
        var isHistoryErased = false
    }

    /// `failed` until a page has said so, `done` until that page was ended with its button.
    let phase = CurrentValueSubject<Phase, Never>(.none)
    let progress = CurrentValueSubject<Progress, Never>(Progress())
    /// The migration page does not show this one.
    private(set) var hasOwnPage = false
    private(set) var asked = Asked()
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
        asked = Asked()
        phase.send(.none)
    }

    /// Whether to ask again before the one that failed is tried once more: what the question said may no longer be all there is to say.
    var asksAgain: Bool {
        if case let .failed(error) = phase.value { error as? LegacyDataCleanupError == .notChecked } else { false }
    }

    /// Whether the last one failed and no page has said so, or its own page still does. That page is for it from now on.
    func showsFailureOnOwnPage() -> Bool {
        guard case .failed = phase.value else { return false }
        hasOwnPage = true
        return true
    }

    /// The finishing button of the page.
    func endFinished() {
        if case .done = phase.value { phase.send(.none) }
    }

    /// Nil while one runs.
    @discardableResult
    func start(
        onOwnPage hasOwnPage: Bool = false, asked: Asked = .init(), _ delete: @escaping () async throws -> Void,
    ) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        hasFailed = false
        self.hasOwnPage = hasOwnPage
        self.asked = asked
        self.delete = delete
        progress.send(Progress(isHistoryErased: asked.isHistoryErased))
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

    /// The one that failed, once more. `answer` is what the question said when it was asked again.
    func startAgain(asked answer: Asked? = nil) {
        guard let delete else { return }
        start(onOwnPage: hasOwnPage, asked: answer ?? asked, delete)
    }
}
