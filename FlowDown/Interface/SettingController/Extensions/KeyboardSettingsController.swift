#if !targetEnvironment(macCatalyst)
    import AlertController
    import AVFAudio
    import Combine
    import ConfigurableKit
    import Speech
    import Storage
    import UIKit

    extension SettingController.SettingContent {
        /// Settings > Extensions > Keyboard with the same rows as the other settings pages.
        final class KeyboardSettingsController: SettingPageController {
            private var cancellables: Set<AnyCancellable> = []
            private var darwinObserver: FileProviderDarwinNotify.Observer?
            private var needsLegacySpeechAuthorization: Bool = {
                if #available(iOS 26.0, *) { return false }
                return true
            }()
            private var speechReadinessTask: Task<Void, Never>?

            deinit { speechReadinessTask?.cancel() }

            init() {
                super.init(title: "Keyboard")
            }

            override func viewDidLoad() {
                super.viewDidLoad()

                SubscriptionAccountSource.shared.accounts
                    .dropFirst()
                    .ensureMainThread()
                    .sink { [weak self] _ in self?.refresh() }
                    .store(in: &cancellables)

                NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
                    .ensureMainThread()
                    .sink { [weak self] _ in self?.refresh() }
                    .store(in: &cancellables)

                darwinObserver = FileProviderDarwinNotify.Observer(name: AppGroup.keyboardSettingsDidChangeNotification) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.refresh()
                    }
                }
            }

            override func viewWillAppear(_ animated: Bool) {
                super.viewWillAppear(animated)
                refresh()
            }

            private func refresh() {
                refreshUI()
                speechReadinessTask?.cancel()
                speechReadinessTask = Task { @MainActor [weak self] in
                    let modernReady = await Self.isModernSpeechAnalyzerReady()
                    guard !Task.isCancelled, let self, needsLegacySpeechAuthorization == modernReady else { return }
                    needsLegacySpeechAuthorization = !modernReady
                    refreshUI()
                }
            }

            override func setupContentViews() {
                super.setupContentViews()

                let status = KeyboardSetupStatus.current()
                let isVoiceAuthorized = status.isMicrophoneAuthorized
                    && (!needsLegacySpeechAuthorization || SFSpeechRecognizer.authorizationStatus() == .authorized)

                addHeader("Setup")
                addInfoRow(
                    icon: "mic",
                    title: "Microphone",
                    description: "Used only while you dictate.",
                    value: isVoiceAuthorized ? String(localized: "Granted") : String(localized: "Authorize"),
                ) { [weak self] _ in
                    if isVoiceAuthorized { UIApplication.shared.openSettings() } else { self?.requestVoicePermissions() }
                }
                addInfoRow(
                    icon: "keyboard",
                    title: "FlowDown Keyboard",
                    description: "In system Settings, open Keyboards, then turn on FlowDown and Allow Full Access.",
                    value: Self.keyboardValue(for: status, hasBeenOpened: KeyboardPreferences.lastActiveDate(in: AppGroup.sharedDefaults) != nil),
                ) { _ in UIApplication.shared.openSettings() }

                addHeader("Speech")
                addInfoRow(
                    icon: "waveform",
                    title: "Voice Subscription",
                    description: "Cleans up punctuation and filler words after you speak.",
                    value: selectedAccount(in: eligibleSignedInAccounts())?.displayName ?? String(localized: "System Voice Only"),
                    menu: { [weak self] _ in self?.subscriptionMenu() ?? [] },
                )
                addFooter("With a subscription, what you say is sent to that service after you stop speaking.")
            }

            /// Full Access is only known once the keyboard has been opened.
            static func keyboardValue(for status: KeyboardSetupStatus, hasBeenOpened: Bool) -> String {
                if !status.isKeyboardAdded { return String(localized: "Set Up") }
                if status.hasFullAccess { return String(localized: "Ready") }
                return hasBeenOpened ? String(localized: "Set Up") : String(localized: "Added")
            }

            private func selectedAccount(in accounts: [KeyboardSubscriptionAccount]) -> KeyboardSubscriptionAccount? {
                guard let id = KeyboardPreferences.selectedAccountID() else { return nil }
                return accounts.first { $0.accountID.caseInsensitiveCompare(id) == .orderedSame }
            }

            private func subscriptionMenu() -> [UIMenuElement] {
                let accounts = eligibleSignedInAccounts()
                let selected = selectedAccount(in: accounts)
                let system = menuAction("System Voice Only", icon: "mic", state: selected == nil ? .on : .off) { [weak self] in
                    self?.selectSystemVoice()
                }
                let subscriptions = accounts.map { account in
                    UIAction(
                        title: account.displayName,
                        subtitle: account.displayName == account.provider.title ? account.accountLabel : nil,
                        image: UIImage(systemName: "sparkles"),
                        state: account.accountID == selected?.accountID ? .on : .off,
                    ) { [weak self] _ in self?.requestSelectSubscription(account) }
                }
                let manage = menuAction("Manage Existing Subscriptions", icon: "person.crop.circle") { [weak self] in
                    self?.openSubscriptionsManagement()
                }
                return [inlineMenu([system] + subscriptions), inlineMenu([manage])]
            }

            // MARK: - Actions

            private func requestVoicePermissions() {
                let currentMic = AVAudioApplication.shared.recordPermission
                if currentMic == .denied {
                    UIApplication.shared.openSettings()
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let micGranted: Bool = if currentMic == .granted {
                        true
                    } else {
                        await AVAudioApplication.requestRecordPermission()
                    }
                    guard micGranted else {
                        self.refresh()
                        return
                    }
                    let modernReady = await Self.isModernSpeechAnalyzerReady()
                    self.needsLegacySpeechAuthorization = !modernReady
                    if !modernReady {
                        let speechStatus = SFSpeechRecognizer.authorizationStatus()
                        if speechStatus == .denied || speechStatus == .restricted {
                            self.refresh()
                            UIApplication.shared.openSettings()
                            return
                        }
                        if speechStatus == .notDetermined {
                            await withCheckedContinuation { continuation in
                                SFSpeechRecognizer.requestAuthorization { @Sendable _ in
                                    continuation.resume()
                                }
                            }
                        }
                    }
                    self.refresh()
                }
            }

            private static func isModernSpeechAnalyzerReady() async -> Bool {
                if #available(iOS 26.0, *) {
                    let locale = SystemSpeechTranscriber.preferredSpeechLocale()
                    if SpeechTranscriber.isAvailable,
                       let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
                    {
                        let transcriber = SpeechTranscriber(
                            locale: resolved,
                            transcriptionOptions: [],
                            reportingOptions: [.volatileResults, .fastResults],
                            attributeOptions: [],
                        )
                        if await AssetInventory.status(forModules: [transcriber]) == .installed {
                            return true
                        }
                    }
                    if let dictLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale),
                       !(await DictationTranscriber.installedLocales).isEmpty
                    {
                        let dictation = DictationTranscriber(
                            locale: dictLocale,
                            contentHints: [.shortForm],
                            transcriptionOptions: [.punctuation],
                            reportingOptions: [.volatileResults, .frequentFinalization],
                            attributeOptions: [],
                        )
                        if await AssetInventory.status(forModules: [dictation]) == .installed {
                            return true
                        }
                    }
                    return false
                }
                return false
            }

            private func eligibleSignedInAccounts() -> [KeyboardSubscriptionAccount] {
                let rawFiles = SubscriptionAccountStore.shared.accounts.value
                var signedInFiles: [(file: ManagedModelFile, provider: KeyboardSubscriptionProvider)] = []
                for file in rawFiles {
                    guard let provider = KeyboardSubscriptionProvider(rawValue: file.provider) else { continue }
                    guard SubscriptionSessions.shared.state(for: file.objectId) == .signedIn else { continue }
                    signedInFiles.append((file, provider))
                }
                let eligibleFiles = signedInFiles.map(\.file)
                return signedInFiles.map { item in
                    let hostLabel = KeyboardSubscriptionScanner.hostLabel(for: item.file, among: eligibleFiles, provider: item.provider)
                    let subtitle = KeyboardSubscriptionScanner.accountSubtitle(for: item.file, provider: item.provider)
                    let mode = KeyboardModelRouter.preferredProcessingMode(for: item.provider, models: item.file.models)
                    return KeyboardSubscriptionAccount(
                        accountID: item.file.objectId,
                        provider: item.provider,
                        displayName: hostLabel,
                        accountLabel: subtitle,
                        region: item.file.account.region,
                        models: item.file.models,
                        processingMode: mode,
                    )
                }
            }

            private func selectSystemVoice() {
                KeyboardPreferences.setSelectedAccountID(nil)
                refreshUI()
            }

            private func requestSelectSubscription(_ account: KeyboardSubscriptionAccount) {
                if KeyboardPreferences.hasAcceptedCloudDisclosure() {
                    KeyboardPreferences.setSelectedAccountID(account.accountID)
                    refreshUI()
                    return
                }

                let providerName = account.provider.title
                let alert = AlertViewController(
                    title: "Send Speech Data to \(providerName)",
                    message: "When you finish speaking, your recording or draft text is sent to \(providerName) to clean up the text. You can switch back to System Voice Only at any time.",
                ) { context in
                    context.addAction(title: "Cancel") {
                        context.dispose()
                    }
                    context.addAction(title: "Continue", attribute: .accent) {
                        context.dispose {
                            KeyboardPreferences.setCloudDisclosureAccepted(true)
                            KeyboardPreferences.setSelectedAccountID(account.accountID)
                            self.refreshUI()
                        }
                    }
                }
                presentOnTop(alert, animated: true)
            }

            private func openSubscriptionsManagement() {
                if let settings = FlowDownLinkRouter.existingSettingController(from: self) {
                    settings.navigate(to: .modelManagement, animated: true)
                } else {
                    navigationController?.pushViewController(SettingController.SettingContent.ModelController(), animated: true)
                }
            }
        }
    }
#endif
