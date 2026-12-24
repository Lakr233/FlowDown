import ConfigurableKit
@_exported import Foundation
@_exported import Logger
import MLX
@_exported import SnapKit
import Storage
@_exported import SwifterSwift
@_exported import UIKit

let logger = Logger.app
_ = LogStore.shared
let disposableResourcesDir = FileManager.default.temporaryDirectory.appendingPathComponent("DisposableResources")

/// Removes what earlier launches left in `folder`. It is moved away at once: what this one puts there from now on, as a file
/// that is being opened, stays however late the rest is removed.
@discardableResult
nonisolated func clearDisposableResources(in folder: URL) -> Task<Void, Never> {
    let parent = folder.deletingLastPathComponent(), prefix = folder.lastPathComponent + "-"
    try? FileManager.default.moveItem(at: folder, to: parent.appendingPathComponent(prefix + UUID().uuidString))
    return Task.detached(priority: .background) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }
}

private func boot() throws -> Never {
    #if !targetEnvironment(simulator)
        RecoveryMode.assertSandboxed()
    #endif

    #if DEBUG
        logger.infoFile("running in DEBUG mode")
        ConfigurableKit.storage = UserDefaultKeyValueStorage(suite: .standard, prefix: "in-house.")
    #endif

    AppEnvironment.bootstrap(try AppEnvironment.Container.live())

    #if targetEnvironment(simulator) || arch(x86_64)
        ConfigurableKit.set(value: false, forKey: MLX.GPU.isSupportedKey)
        assert(!MLX.GPU.isSupported)
    #else
        ConfigurableKit.set(value: true, forKey: MLX.GPU.isSupportedKey)
        assert(MLX.GPU.isSupported)
    #endif

    _ = ModelManager.shared
    _ = ModelToolsManager.shared
    _ = ConversationManager.shared
    _ = MCPService.shared

    clearDisposableResources(in: disposableResourcesDir)

    #if targetEnvironment(macCatalyst)
        _ = UpdateManager.shared
        FLDCatalystHelper.shared.install()
    #endif

    _ = ChatSelection.shared

    _ = UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
    fatalError("UIApplicationMain returned unexpectedly.")
}

do {
    try boot()
} catch {
    logger.errorFile("startup failed \(error)")
    RecoveryMode.launch(with: error)
}
