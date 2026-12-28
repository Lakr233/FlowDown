import AlertController
import ChatClientKit
import ConfigurableKit
import MarkdownView
import MLX
import os
import ScrubberKit
import Storage
import UIKit

@objc(AppDelegate)
class AppDelegate: UIResponder, UIApplicationDelegate {
    private var menuCommandsRebuildObserver: MenuCommandsRebuildObserver?
    private var isPresentingExitConfirmation = false
    #if os(iOS) && !targetEnvironment(macCatalyst)
        private var filePresenterLifecycleObservers: [NSObjectProtocol] = []
    #endif

    /// A first upgrade always waits for "Continue", whatever the state of the app: with scenes it is `.background` here even when
    /// the app was opened by its icon.
    static func startMigration(isRunningTests: Bool) {
        DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: !isRunningTests)
    }

    func application(_: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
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
        if !isMigrationPreview { Self.startMigration(isRunningTests: isRunningTests) }
        #if DEBUG
            if isMigrationPreview { ConversationManager.listConversationFilesAtLaunch() }
        #endif
        if !isRunningTests {
            NotificationCenter.default.addObserver(
                forName: ConversationDownloadRequester.networkDidRecoverNotification,
                object: nil,
                queue: nil,
            ) { _ in
                DataAreaMigrationCoordinator.shared.resumeSession()
            }
        }
        DataAreaSyncStatusMonitor.shared.start()
        #if os(iOS) && !targetEnvironment(macCatalyst)
            BackgroundSyncCoordinator.shared.registerTasksAtLaunch(isRunningTests: isRunningTests)
            if !isRunningTests {
                installFilePresenterBackgroundLifecycle()
            }
        #endif
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.register()
        #endif
        // Exports and Generated Images, made in the background: in the Files app on iPhone and iPad, in iCloud Drive on a
        // Mac when iCloud is there and sync is on.
        if !isRunningTests {
            ConversationManager.shared.sweepOrphanedStagedLargeTextFiles()
            PublicFolder.prepare()
            #if !targetEnvironment(macCatalyst)
                Task.detached(priority: .utility) {
                    KeyboardRecoveryStore().removeExpired()
                    KeyboardUploadCopy.removeAbandoned()
                }
            #endif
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
        if !RecoveryMode.isActivated { logger.errorFile("ERROR: Failed to register for notifications: \(error.logCode)") }
    }

    func application(_: UIApplication, didReceiveRemoteNotification _: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // FlowDown 6.0 uses file-based iCloud Drive sync and ignores legacy 5.x CloudKit push notifications.
        completionHandler(.noData)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
        /// Unregisters `NSFilePresenter`s before iOS suspends the process and re-registers them on foreground return
        /// so cross-process coordinated writes from `FlowDownFileProvider` never cause `filecoordinationd` to SIGKILL
        /// the suspended app.
        private func installFilePresenterBackgroundLifecycle() {
            guard filePresenterLifecycleObservers.isEmpty else { return }
            let center = NotificationCenter.default
            let backgroundObserver = center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main,
            ) { _ in
                DataAreaMigrationCoordinator.shared.appDidEnterBackground()
                let taskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
                let finish: @Sendable () -> Void = {
                    let id = taskLock.withLock { current -> UIBackgroundTaskIdentifier in
                        let previous = current
                        current = .invalid
                        return previous
                    }
                    guard id != .invalid else { return }
                    DispatchQueue.main.async {
                        UIApplication.shared.endBackgroundTask(id)
                    }
                }
                let taskId = UIApplication.shared.beginBackgroundTask(withName: "FlowDown.SuspendFilePresenters") {
                    finish()
                }
                taskLock.withLock { $0 = taskId }
                DataAreaFilePresenterRegistry.suspendForBackground {
                    finish()
                }
            }
            let foregroundObserver = center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main,
            ) { _ in
                DataAreaFilePresenterRegistry.resumeForForeground()
                DataAreaMigrationCoordinator.shared.appWillEnterForeground()
            }
            filePresenterLifecycleObservers = [backgroundObserver, foregroundObserver]
        }
    #endif

    #if targetEnvironment(macCatalyst)
        /// Quit from the Dock, or by the system as it shuts down.
        func applicationWillTerminate(_: UIApplication) { saveDraftsThenExit {} }

        @objc func terminate(_: Any?) { requestApplicationExit() }
        @objc override func performClose(_: Any?) { requestApplicationExit() }

        func requestApplicationExit() {
            guard ConversationSessionManager.shared.hasExecutingSessions else { return saveDraftsThenExit { terminateApplication() } }
            guard !isPresentingExitConfirmation else { return }
            guard let rootViewController = mainWindow?.rootViewController else { return saveDraftsThenExit { terminateApplication() } }
            isPresentingExitConfirmation = true
            let alert = AlertViewController(title: "Exit", message: "Exiting now will interrupt the running conversation.") { [weak self] context in
                context.addAction(title: "Cancel") {
                    self?.isPresentingExitConfirmation = false
                    context.dispose()
                }
                context.addAction(title: "Exit", attribute: .accent) {
                    self?.isPresentingExitConfirmation = false
                    context.dispose { saveDraftsThenExit { terminateApplication() } }
                }
            }
            rootViewController.topMostController.present(alert, animated: true)
        }
    #endif
}

/// Drafts are saved a second after the last change, which a quit would not wait for. It waits here instead, but never
/// longer than `timeout`.
@MainActor
func saveDraftsThenExit(timeout: DispatchTimeInterval = .seconds(2), save: (@Sendable () -> Void)? = nil, exit: () -> Void) {
    // The app never got as far as having drafts, and its storage may be what is broken.
    guard !RecoveryMode.isActivated else { return exit() }
    let save = save ?? ConversationManager.shared.makeRichEditorObjectsSave()
    let saved = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        save()
        saved.signal()
    }
    if saved.wait(timeout: .now() + timeout) == .timedOut { Logger.app.errorFile("quitting before the drafts are saved") }
    exit()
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
