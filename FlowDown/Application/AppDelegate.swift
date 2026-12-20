import AlertController
import ChatClientKit
import CloudKit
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
        // The 6.0 path (switch on): the data area opened (step 2's files moved first, before any package is touched), then
        // the files of conversations deleted before the app could remove them, then the conversation files listed for the
        // conversation list (step 3), all off the main thread. Legacy CloudKit SyncEngine, 30-day purge, and database
        // shrink are disabled on 6.0 so legacy `Objects.db` stays strictly read-only on disk until 6.1 (step 3, commit 8).
        if ConversationSessionManager.usesConversationFile() {
            // The main thread never waits for the files of the data area (step 3, commit 3.5): a wait left on it asserts in
            // DEBUG (not in tests, which wait on purpose to check what was written) and is timed.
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
        } else {
            application.registerForRemoteNotifications()
            Task {
                await syncEngine.migrateSyncScopeIfNeeded()
                if SyncEngine.isSyncEnabled { try? await syncEngine.fetchChanges() }
            }
            sdb.clearDeletedRecords()
            DatabaseShrinkScheduler.install()
        }
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.register()
        #endif
        return true
    }

    func application(_: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken _: Data) {
        if !RecoveryMode.isActivated { logger.infoFile("Did register for remote notifications") }
    }
    func application(_: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        if !RecoveryMode.isActivated { logger.errorFile("ERROR: Failed to register for notifications: \(error.localizedDescription)") }
    }

    func application(_: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // On 6.0 (switch on), ignore legacy CloudKit push notifications and never call `syncEngine.fetchChanges()`.
        guard !ConversationSessionManager.usesConversationFile() else { return completionHandler(.noData) }
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo) else { return completionHandler(.noData) }
        logger.infoFile("Received cloudkit notification: \(notification)")
        guard notification.containerIdentifier == CloudKitConfig.containerIdentifier else { return completionHandler(.noData) }
        Task {
            do {
                logger.infoFile("cloudkit notification fetchChanges")
                try await syncEngine.fetchChanges()
                completionHandler(.newData)
            } catch {
                logger.errorFile("cloudkit notification fetchLatestChanges: \(error)")
                completionHandler(.failed)
            }
        }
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
