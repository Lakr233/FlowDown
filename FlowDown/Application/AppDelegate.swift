import AlertController
import ChatClientKit
import ConfigurableKit
import MarkdownView
import MLX
import ScrubberKit
import Storage
import UIKit

@objc(AppDelegate)
class AppDelegate: UIResponder, UIApplicationDelegate {
    private var menuCommandsRebuildObserver: MenuCommandsRebuildObserver?
    private var isPresentingExitConfirmation = false

    static func shouldAwaitFirstUpgradeConfirmation(
        isRunningTests: Bool,
        applicationState: UIApplication.State,
    ) -> Bool {
        !isRunningTests && applicationState != .background
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard !RecoveryMode.isActivated else { return true }
        // Download failures of conversation packages, for the list's red dots (before the first request can fail).
        ConversationDownloadFailures.shared.install()
        #if DEBUG
            // Simulator screenshots in another language: launch with `FLOWDOWN_DEBUG_LANGUAGE=zh-Hans`, then relaunch.
            if let language = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_LANGUAGE"], !language.isEmpty {
                UserDefaults.standard.set([language], forKey: "AppleLanguages")
            }
        #endif

        UITableView.appearance().backgroundColor = .clear
        UIButton.appearance().tintColor = .accent
        UITextView.appearance().tintColor = .accent
        UINavigationBar.appearance().tintColor = .accent
        UISwitch.appearance().onTintColor = .accent
        UIUserInterfaceStyle.subscribeToConfigurableItem()
        MLX.GPU.startMemoryPressureMonitoring()
        EditorBehavior.subscribeToConfigurableItem()
        MarkdownTheme.subscribeToConfigurableItem()
        MessageContentWidth.subscribeToConfigurableItem()
        TranslationSettings.subscribeToConfigurableItem()
        ScrubberConfiguration.setup()
        ModelManager.removeRetiredSettings()
        RetiredAudioSettings.remove()
        BrandingLabel.removeRetiredBrandingText()
        RetiredMemorySettings.remove()

        AlertControllerConfiguration.alertImage = .avatar
        AlertControllerConfiguration.accentColor = .accent
        AlertControllerConfiguration.backgroundColor = .background
        AlertControllerConfiguration.separatorColor = SeparatorView.color
        DefaultMessageSanitizerConfiguration.placeholderText = String(localized: "Continue if not finished")

        menuCommandsRebuildObserver = MenuCommandsRebuildObserver()
        // The 6.0 data-area startup runs entirely off the main thread: opens the active data area, runs Phase 1/2
        // migration from the strictly read-only legacy `Objects.db` when present, cleans up pending deletions, and
        // populates the conversation and small-file managers.
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if !isRunningTests { DataAreaQueue.forbidsMainThreadWaits = true }
        #if DEBUG
            let isMigrationPreview = MigrationFlowPreviewScenario.current != nil
        #else
            let isMigrationPreview = false
        #endif
        if !isMigrationPreview {
            DataAreaMigrationCoordinator.shared.startAtLaunch(
                awaitUserConfirmationOnFirstUpgrade: Self.shouldAwaitFirstUpgradeConfirmation(
                    isRunningTests: isRunningTests,
                    applicationState: application.applicationState,
                ),
            )
        }
        DataAreaSyncStatusMonitor.shared.start()
        #if os(iOS) && !targetEnvironment(macCatalyst)
            BackgroundSyncCoordinator.shared.registerTasksAtLaunch(isRunningTests: isRunningTests)
        #endif
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.register()
        #endif
        // Exports and Generated Images, made in the background: in the local Files folder on iPhone and iPad, and in
        // the public iCloud Drive folder when iCloud is there and sync is on.
        if !isRunningTests {
            PublicFolder.prepare()
            #if DEBUG
                PublicFolder.saveDebugGeneratedImageIfRequested()
            #endif
        }
        return true
    }

    func application(_: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken _: Data) {
        if !RecoveryMode.isActivated { logger.infoFile("Did register for remote notifications") }
    }
    func application(_: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        if !RecoveryMode.isActivated { logger.errorFile("ERROR: Failed to register for notifications: \(error.localizedDescription)") }
    }

    func application(_: UIApplication, didReceiveRemoteNotification _: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // FlowDown 6.0 uses file-based iCloud Drive sync and ignores legacy 5.x CloudKit push notifications.
        completionHandler(.noData)
    }

    #if targetEnvironment(macCatalyst)
        @objc func terminate(_: Any?) { requestApplicationExit() }
        @objc override func performClose(_: Any?) { requestApplicationExit() }

        func requestApplicationExit() {
            guard ConversationSessionManager.shared.hasExecutingSessions else { terminateApplication() }
            guard !isPresentingExitConfirmation else { return }
            guard let rootViewController = mainWindow?.rootViewController else { terminateApplication() }
            isPresentingExitConfirmation = true
            let alert = AlertViewController(title: "Exit", message: "Exiting now will interrupt the running conversation.") { [weak self] context in
                context.addAction(title: "Cancel") {
                    self?.isPresentingExitConfirmation = false
                    context.dispose()
                }
                context.addAction(title: "Exit", attribute: .accent) {
                    self?.isPresentingExitConfirmation = false
                    context.dispose { terminateApplication() }
                }
            }
            rootViewController.topMostController.present(alert, animated: true)
        }
    #endif
}

func terminateApplication() -> Never {
    #if targetEnvironment(macCatalyst)
        exit(0)
    #else
        UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
        Task.detached {
            try? await Task.sleep(for: .seconds(1))
            exit(0)
        }
        sleep(5)
        fatalError()
    #endif
}
