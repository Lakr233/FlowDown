import Combine
import Foundation
import Storage

/// "Reset and Delete iCloud Data": what is in iCloud first, then everything on this device. The app closes at the end, so its
/// page cannot be left.
@MainActor
final class ICloudResetRun {
    static let shared = ICloudResetRun()

    enum Phase {
        case none
        case iCloud
        case device
        /// Nothing on this device was deleted.
        case failed(any Error)
        /// The app was closed before the end, in an earlier launch.
        case closed(isICloudDeleted: Bool)
    }

    /// What is left to do, kept in a file until the end: the app can be closed at any time.
    private struct Unfinished: Codable {
        enum Stage: String, Codable {
            case iCloud
            case device
        }

        var stage = Stage.iCloud
        /// Whose iCloud is deleted: the archived identity token.
        var account: Data?
        /// The iCloud data area that was deleted, for `DataMaintenance.deletedICloudArea`.
        var area: String?

        static var stored: Self? {
            (try? Data(contentsOf: DataMaintenance.unfinishedResetURL)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        }
    }

    /// Whether iCloud is emptied and this device is not yet: nothing that is still here may go there, not from the old data
    /// either. "Try Again" does not delete iCloud a second time.
    nonisolated static var holdsWhatIsHere: Bool { Unfinished.stored?.stage == .device }

    let phase = CurrentValueSubject<Phase, Never>(.none)
    /// Replaced by tests.
    var deleteICloudData: (_ account: Data?) async throws -> Void = { try await DataMaintenance.deleteICloudData(willReset: true, account: $0) }
    var reset: () async -> Void = { await DataMaintenance.reset() }

    var isRunning: Bool {
        switch phase.value {
        case .iCloud, .device: true
        case .none, .failed, .closed: false
        }
    }

    private var left: Unfinished?

    /// At launch. Nothing is deleted by itself: there can be something new by now. The person is told once what is left.
    func findClosed() {
        guard case .none = phase.value, let stored = Unfinished.stored else { return }
        left = stored
        phase.send(.closed(isICloudDeleted: stored.stage == .device))
    }

    var wasClosed: Bool { if case .closed = phase.value { true } else { false } }

    /// The person has seen it.
    func forgetClosed() {
        guard wasClosed else { return }
        let wasHeld = left?.stage == .device
        left = nil
        DataMaintenance.forgetUnfinishedReset()
        phase.send(.none)
        guard wasHeld else { return }
        DataAreaSwitchCoordinator.shared.continueMoveAfterLaunch()
        Task.detached(priority: .utility) {
            await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
            await DataAreaSwitchCoordinator.shared.runSerializedOperation(keepsArea: true) {
                guard let area = FDConvDataArea.activeArea else { return }
                DataAreaMigrationCoordinator.shared.handleActiveAreaChanged(to: area)
            }
        }
    }

    private func note(_ unfinished: Unfinished) {
        left = unfinished
        do { try JSONEncoder().encode(unfinished).write(to: DataMaintenance.unfinishedResetURL, options: .atomic) } catch {
            Logger.app.errorFile("[DataMaintenance] cannot store that the reset has begun: \(error.logCode)")
        }
    }

    private init() {}

    /// Nil while one runs.
    @discardableResult
    func start() -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        let account = FDConvDataArea.accountToken
        phase.send(.iCloud)
        note(.init(account: account))
        return Task {
            do { try await deleteICloudData(account) } catch {
                Logger.app.errorFile("[DataMaintenance] cannot delete the iCloud data: \(error.logCode)")
                DataMaintenance.forgetUnfinishedReset()
                return phase.send(.failed(error))
            }
            noteICloudDeleted()
            phase.send(.device)
            await reset()
        }
    }

    /// At once when the folder and the keys are gone: the rest of the deletion takes a while, and the app can be closed in it.
    func noteICloudDeleted() {
        guard case .iCloud = phase.value, let left else { return }
        note(.init(stage: .device, account: left.account, area: DataMaintenance.deletedICloudArea))
    }

    /// Goes on with what is left. iCloud is not deleted twice: there can be something new in it by now. And only that of the
    /// account signed in when the person asked for it.
    @discardableResult
    func tryAgain() -> Task<Void, Never>? {
        guard !isRunning, let left else { return nil }
        guard left.stage == .iCloud else {
            phase.send(.device)
            DataMaintenance.deletedICloudArea = left.area
            return Task { await reset() }
        }
        guard DataAreaAccountIdentity.tokensEqual(left.account, FDConvDataArea.accountToken) else {
            DataMaintenance.forgetUnfinishedReset()
            phase.send(.failed(DataMaintenanceError.iCloudUnavailable))
            return nil
        }
        return start()
    }
}
