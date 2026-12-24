import Combine
import Foundation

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
    }

    let phase = CurrentValueSubject<Phase, Never>(.none)
    /// Replaced by tests.
    var deleteICloudData: () async throws -> Void = { try await DataMaintenance.deleteICloudData(willReset: true) }
    var reset: () async -> Void = { await DataMaintenance.reset() }

    var isRunning: Bool {
        switch phase.value {
        case .iCloud, .device: true
        case .none, .failed: false
        }
    }

    private init() {}

    /// Nil while one runs.
    @discardableResult
    func start() -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        phase.send(.iCloud)
        return Task {
            do { try await deleteICloudData() } catch {
                Logger.app.errorFile("[DataMaintenance] cannot delete the iCloud data: \(error.logCode)")
                return phase.send(.failed(error))
            }
            phase.send(.device)
            await reset()
        }
    }
}
