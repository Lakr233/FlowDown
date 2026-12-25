import AlertController
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// What the iCloud Sync switch says when it was used and a conversation is missing in the list since.
@Suite(.serialized, .globalAppState)
struct SyncSwitchNoticeTests {
    typealias F = DataAreaFixtures

    private static let notMoved = [
        "Some Items Could Not Be Moved to iCloud", "They are still on this device, but won't appear for now. FlowDown will try again automatically.",
    ]
    private static let notDownloaded = [
        "Some Items Could Not Be Copied",
        "Some items in iCloud have not finished downloading and were not copied to this device. Turn iCloud Sync back on while online to access them.",
    ]
    private static let ofAnotherAccount = [
        "Some Items Belong to Another Apple Account",
        "They are from the Apple Account you used before and were not moved to iCloud for the current account. They are still on this device. To see them again, sign in to that account or turn off iCloud Sync.",
    ]
    private static let notCopied = ["Some Items Could Not Be Copied", "They are still in iCloud. Turn iCloud Sync back on to see them."]

    enum Problem: String, CaseIterable, Sendable {
        case none, unreadable, notDownloaded, both

        var hasUnreadable: Bool { self == .unreadable || self == .both }
        var hasNotDownloaded: Bool { self == .notDownloaded || self == .both }
    }

    @Test(arguments: Problem.allCases) @MainActor
    func `with sync turned on it is said that a conversation could not be moved, which is still on this device`(_ problem: Problem) async throws {
        try await Self.withTwoChats(syncOn: false) { device, local, bread, milk in
            let package = try #require(FDConvStore.existingPackage(conversationId: bread, root: local.conversationsURL))
            if problem.hasNotDownloaded {
                let other = try #require(FDConvStore.existingPackage(conversationId: milk, root: local.conversationsURL))
                let path = try #require(FDConvStore.relativePath(ofPackage: other, root: local.conversationsURL))
                let inICloud = device.sandbox.container.appendingPathComponent("FlowDown/Conversations/\(path)", isDirectory: true)
                _ = try F.placeholder(for: inICloud)
            }
            try await Self.whileUnreadable(problem.hasUnreadable ? package : nil) {
                let said = try await Self.setSync(true, on: device)
                #expect(said == (problem.hasUnreadable ? Self.notMoved : nil))
                #expect(FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: package).path) == problem.hasUnreadable)
            }
        }
    }

    @Test(arguments: Problem.allCases) @MainActor
    func `with sync turned off it is said that a conversation could not be copied, which is still in iCloud`(_ problem: Problem) async throws {
        try await Self.withTwoChats(syncOn: true) { device, iCloud, bread, milk in
            let package = try #require(FDConvStore.existingPackage(conversationId: bread, root: iCloud.conversationsURL))
            if problem.hasNotDownloaded {
                let other = try #require(FDConvStore.existingPackage(conversationId: milk, root: iCloud.conversationsURL))
                try FileManager.default.moveItem(at: other, to: device.sandbox.container.appendingPathComponent("in-icloud", isDirectory: true))
                _ = try F.placeholder(for: other)
            }
            try await Self.whileUnreadable(problem.hasUnreadable ? package : nil) {
                let said = try await Self.setSync(false, on: device)
                #expect(said == (problem.hasUnreadable ? Self.notCopied : problem.hasNotDownloaded ? Self.notDownloaded : nil))
                #expect(FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: package).path))
            }
        }
    }

    @Test(arguments: [Problem.none, .unreadable]) @MainActor
    func `with sync turned on it is said that a conversation belongs to another account, after what could not be moved`(_ problem: Problem) async throws {
        try await Self.withTwoChats(syncOn: false) { device, local, bread, milk in
            let package = try #require(FDConvStore.existingPackage(conversationId: bread, root: local.conversationsURL))
            let other = try #require(FDConvStore.existingPackage(conversationId: milk, root: local.conversationsURL))
            let path = try #require(FDConvStore.relativePath(ofPackage: other, root: local.conversationsURL))
            var record = ICloudMoveRecord()
            record.accounts["other"] = .init(token: DataAreaSandbox.tokenB, items: [path])
            try JSONEncoder().encode(record).write(to: ICloudMoveStore.fileURL(in: device.sandbox.directories.local))
            try await Self.whileUnreadable(problem.hasUnreadable ? package : nil) {
                let said = try await Self.setSync(true, on: device)
                #expect(said == (problem.hasUnreadable ? Self.notMoved : Self.ofAnotherAccount))
                #expect(FileManager.default.fileExists(atPath: other.path))
            }
            guard !problem.hasUnreadable else { return }

            // Once it is deleted, nothing is left to be named.
            _ = try await Self.setSync(false, on: device)
            ConversationManager.shared.deleteConversation(identifier: milk)
            await device.settle()
            #expect(!FileManager.default.fileExists(atPath: other.path))
            #expect(try await Self.setSync(true, on: device) == nil)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `the switch in Data Control shows what is said`(_ enabled: Bool) async throws {
        try await Self.withTwoChats(syncOn: !enabled) { device, area, bread, _ in
            let package = try #require(FDConvStore.existingPackage(conversationId: bread, root: area.conversationsURL))
            try await Self.whileUnreadable(package) {
                let page = SettingController.SettingContent.DataControlController()
                try await withAsyncWindow(root: page, makeKey: true) { window, _ in
                    // In a window that is not drawn, an alert is taken down again as soon as it is presented.
                    window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                    page.setSync(enabled)
                    try? await ConvTest.waitUntil(timeout: .seconds(20)) {
                        page.presentedViewController is AlertViewController && !(page.presentedViewController is AlertProgressIndicatorViewController)
                    }
                    let shown = page.presentedViewController
                    let texts = shown.map { Self.texts(in: $0.view) } ?? []
                    #expect(texts.starts(with: enabled ? Self.notMoved : Self.notCopied), "\(String(describing: shown)): \(texts)")
                    #expect(FDConvDataArea.activeArea?.kind == (enabled ? .iCloud : .local))
                    try await Task.sleep(for: .seconds(1))
                    #expect(shown != nil && page.presentedViewController === shown, "it stays until it is closed")
                    page.dismiss(animated: false)
                }
                await device.settle()
                if let area = FDConvDataArea.activeArea { device.sandbox.track(area) }
            }
        }
    }

    // MARK: Helpers

    @MainActor
    private static func withTwoChats(
        syncOn: Bool, _ body: @MainActor (_ device: SyncedDevice, _ area: any DataArea, _ bread: String, _ milk: String) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with("switch-notice") { device in
            SyncSettings.setSyncEnabled(syncOn)
            let area = try await device.launch()
            try #require(area.kind == (syncOn ? .iCloud : .local))
            var ids: [String] = []
            for title in ["Bread", "Milk"] {
                let id = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: title)
                    $0.update(\.shouldAutoRename, to: false)
                }.id
                await ConversationSessionManager.shared.session(for: id).waitUntilOpen()
                await device.settle()
                ids.append(id)
            }
            try await body(device, area, ids[0], ids[1])
        }
    }

    /// The file of `package` cannot be read while `body` runs.
    @MainActor
    private static func whileUnreadable(_ package: URL?, _ body: @MainActor () async throws -> Void) async throws {
        guard let package else { return try await body() }
        let file = ConversationPackage.jsonlURL(package: package).path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file) }
        try await body()
    }

    /// Turns sync on or off and returns what is said after it, nil when nothing is.
    @MainActor
    private static func setSync(_ enabled: Bool, on device: SyncedDevice) async throws -> [String]? {
        let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(enabled)
        await device.settle()
        if let area = FDConvDataArea.activeArea { device.sandbox.track(area) }
        return outcome.notice.map { [String(localized: $0.title), String(localized: $0.message)] }
    }

    @MainActor
    private static func texts(in view: UIView) -> [String] {
        let own = (view as? UILabel)?.text ?? (view as? UITextView)?.text
        return [own].compactMap(\.self).filter { !$0.isEmpty } + view.subviews.flatMap(texts(in:))
    }
}
