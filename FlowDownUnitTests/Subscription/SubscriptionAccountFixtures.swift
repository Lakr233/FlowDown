import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// `.fdmm` files for the tests.
enum SubscriptionAccounts {
    static let creationMs: Int64 = 1_766_000_000_000

    static func file(
        id: String = UUID().uuidString, provider: String = "chatgpt", email: String = "someone@example.invalid",
        creationMs: Int64 = creationMs, modifiedMs: Int64? = nil,
    ) -> ManagedModelFile {
        let model = ManagedModelFile.Model(identifier: "gpt-test", name: "GPT Test", capabilities: [.tool, .visual], contextLength: 272_000)
        var file = ManagedModelFile(
            objectId: id, provider: provider, account: .init(subject: "subject-of-\(email)", email: email, clientID: "client-of-flowdown"),
            models: [model], creation: Date(timeIntervalSince1970: Double(creationMs) / 1000),
        )
        if let modifiedMs {
            file.modified = Date(timeIntervalSince1970: Double(modifiedMs / 1000))
            file.modifiedMs = modifiedMs
        }
        return file
    }

    /// The same account as a FlowDown to come could write it, which this one cannot read.
    static func ofNewerVersion(_ file: ManagedModelFile) throws -> Data {
        var plist = try #require(PropertyListSerialization.propertyList(from: file.encode(), format: nil) as? [String: Any])
        plist["formatVersion"] = ManagedModelFile.currentFormatVersion + 1
        plist["account"] = nil
        plist["accounts"] = ["said in another way"]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func url(_ id: String, in area: any DataArea) -> URL { SmallFileKind.managedModel.fileURL(in: area, id: id) }
    static func markerURL(_ id: String, in area: any DataArea) -> URL { SmallFileKind.managedModel.markerURL(in: area, id: id) }

    /// The names in `ManagedModels/`.
    static func names(in area: any DataArea) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: area.managedModelsURL.path)) ?? []).sorted()
    }
}

/// What `SubscriptionAccountStore` tells the owner of the sign-ins from now on, until this goes.
@MainActor
final class SubscriptionSignOuts {
    /// Of `removals`, in their order.
    private(set) var ids: [String] = []
    private var subscription: AnyCancellable?
    private let erased = OSAllocatedUnfairLock(initialState: 0)
    /// How often all sign-ins of this device had to go.
    var eraseCount: Int { erased.withLock { $0 } }
    private let eraseBefore = SubscriptionAccountStore.eraseCredentials

    init() {
        subscription = SubscriptionAccountStore.shared.removals.sink { [weak self] id in
            MainActor.assumeIsolated { self?.ids.append(id) }
        }
        SubscriptionAccountStore.eraseCredentials = { [erased] in erased.withLock { $0 += 1 } }
    }

    deinit { SubscriptionAccountStore.eraseCredentials = eraseBefore }
}
