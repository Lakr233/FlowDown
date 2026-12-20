@preconcurrency @testable import FlowDown
import Foundation
import Testing

/// Commit 11's fixes of the review of commit 10 (Ato) for thread-safe package root access.
@Suite(.serialized, .globalAppState)
struct FDConvReviewTenFilesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    // MARK: The Package Root

    /// Review of commit 10, not verified then: `FDConvSession.packageRoot` was a plain static variable, read from the
    /// sync actor, the database's queues and the launch clean-up's queue while tests set it. It is kept under a lock now:
    /// read and set from many threads at once, it gives one of the values set (and the thread sanitizer finds no race).
    @Test
    func `the package root is read and set from many threads at once`() async throws {
        let original = FDConvSession.packageRoot
        defer { FDConvSession.packageRoot = original }
        let roots = (0 ..< 4).map { FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-root-\($0)", isDirectory: true) }
        await withTaskGroup(of: Void.self) { group in
            for index in 0 ..< 8 {
                group.addTask {
                    for step in 0 ..< 500 {
                        if index.isMultiple(of: 2) {
                            let root = roots[(index + step) % roots.count]
                            FDConvSession.packageRoot = { root }
                        } else {
                            _ = try? FDConvSession.packageRoot()
                        }
                    }
                }
            }
        }
        #expect(try roots.contains(FDConvSession.packageRoot()))
    }
}
