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

private func boot() throws -> Never {
    #if !targetEnvironment(simulator)
        RecoveryMode.assertSandboxed()
    #endif

    #if DEBUG
        logger.infoFile("running in DEBUG mode")
        ConfigurableKit.storage = UserDefaultKeyValueStorage(suite: .standard, prefix: "in-house.")
    #endif

    DisposableResources.setAside()
    AppEnvironment.bootstrap(try AppEnvironment.Container.live())

    #if targetEnvironment(simulator) || arch(x86_64)
        ConfigurableKit.set(value: false, forKey: MLX.GPU.isSupportedKey)
        assert(!MLX.GPU.isSupported)
    #else
        ConfigurableKit.set(value: true, forKey: MLX.GPU.isSupportedKey)
        assert(MLX.GPU.isSupported)
    #endif

    _ = ModelManager.shared
    MainActor.assumeIsolated { SubscriptionAccountSource.shared.connect() }
    _ = ModelToolsManager.shared
    _ = ConversationManager.shared
    _ = MCPService.shared

    Task.detached(priority: .background) {
        DisposableResources.removeSetAside()
        LegacySQLiteReader.removeStaleSnapshots()
    }

    #if targetEnvironment(macCatalyst)
        UpdateManager.shared.removeOutdatedDownloads()
        FLDCatalystHelper.shared.install()
    #endif

    _ = ChatSelection.shared

    _ = UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
    fatalError("UIApplicationMain returned unexpectedly.")
}

do {
    try boot()
} catch {
    logger.errorFile("startup failed \(error.logCode)")
    RecoveryMode.launch(with: error)
}
