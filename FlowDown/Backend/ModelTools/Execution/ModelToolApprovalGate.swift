import Combine
import Foundation

struct ModelToolApprovalRequest: Equatable, Sendable {
    let id: UUID
    let toolName: String
    let icon: String
    let source: String?
    let reason: String?
    let summary: String?
    let arguments: String
    var argumentOrder: [String] = []
    /// Code the card keeps behind View Details until the user taps it, such as the script `flowdown_script` runs.
    var code: String? = nil
}

enum ModelToolApprovalDecision: Sendable, Equatable { case approve, deny }

/// Holds the call waiting for the user; a decision or task cancellation resumes it (defaulting to deny).
final class ModelToolApprovalGate: @unchecked Sendable {
    let pendingRequest = CurrentValueSubject<ModelToolApprovalRequest?, Never>(nil)
    private let lock = NSLock()
    private var waiting: (id: UUID, continuation: CheckedContinuation<ModelToolApprovalDecision, Never>)?

    func request(_ request: ModelToolApprovalRequest) async -> ModelToolApprovalDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: .deny)
                    return
                }
                let replaced = waiting
                waiting = (request.id, continuation)
                lock.unlock()
                // Calls run one at a time; anything still waiting is stale.
                replaced?.continuation.resume(returning: .deny)
                DispatchQueue.main.async { self.pendingRequest.send(request) }
            }
        } onCancel: { resolve(request.id, with: .deny) }
    }

    func resolve(_ id: UUID, with decision: ModelToolApprovalDecision) {
        lock.lock()
        guard let entry = waiting, entry.id == id else {
            lock.unlock()
            return
        }
        waiting = nil
        lock.unlock()
        DispatchQueue.main.async { self.pendingRequest.send(nil) }
        entry.continuation.resume(returning: decision)
    }
}
