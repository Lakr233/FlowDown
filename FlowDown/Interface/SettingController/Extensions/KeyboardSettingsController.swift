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
            /// For tests, which have their own.
            var sessions = SubscriptionSessions.shared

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
                KeyboardPreferences.migrateFormerSelection(accounts: signedInAccounts().map { ($0.accountID, $0.provider) })
                refresh()
                // The download goes on when this page is closed.
                Task { [weak self] in
                    await SystemSpeechFileTranscriber().prepare(SystemSpeechLanguages.candidates)
                    self?.refreshSpeechReadiness()
                }
            }

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                confirmPendingServices()
            }

            private func refresh() {
                refreshUI()
                refreshSpeechReadiness()
            }

            private func refreshSpeechReadiness() {
                speechReadinessTask?.cancel()
                speechReadinessTask = Task { @MainActor [weak self] in
                    let needsPermission = await SystemSpeechFileTranscriber.needsPermission(for: SystemSpeechLanguages.candidates)
                    guard !Task.isCancelled, let self, needsLegacySpeechAuthorization != needsPermission else { return }
                    needsLegacySpeechAuthorization = needsPermission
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

                let accounts = signedInAccounts()
                addHeader("Speech")
                addInfoRow(
                    icon: "waveform",
                    title: "Speech to Text",
                    description: "Turns what you say into text, word for word.",
                    value: speechTitle(among: accounts),
                    menu: { [weak self] _ in self?.speechMenu() ?? [] },
                )

                addHeader("Text Actions")
                addInfoRow(
                    icon: "sparkles",
                    title: "Model",
                    description: "Used when you tap Tidy or Translate.",
                    value: KeyboardServiceSelection.textActionAccount(among: accounts)?.displayName ?? String(localized: "None"),
                    menu: { [weak self] _ in self?.textActionMenu() ?? [] },
                )
            }

            /// Full Access is only known once the keyboard has been opened.
            static func keyboardValue(for status: KeyboardSetupStatus, hasBeenOpened: Bool) -> String {
                if !status.isKeyboardAdded { return String(localized: "Set Up") }
                if status.hasFullAccess { return String(localized: "Ready") }
                return hasBeenOpened ? String(localized: "Set Up") : String(localized: "Added")
            }

            private func speechTitle(among accounts: [KeyboardSubscriptionAccount]) -> String {
                switch KeyboardServiceSelection.transcription(among: accounts) {
                case .systemVoice: String(localized: "System Voice")
                case let .account(account): account.displayName
                case .signedOut: String(localized: "Not Signed In")
                }
            }

            /// System Voice, ChatGPT, OpenRouter, then the others in the order of the accounts.
            func speechMenu() -> [UIMenuElement] {
                let accounts = signedInAccounts()
                let selection = KeyboardServiceSelection.transcription(among: accounts)
                let system = menuAction("System Voice", icon: "mic", state: selection == .systemVoice ? .on : .off) { [weak self] in
                    KeyboardPreferences.setTranscriptionAccountID(nil)
                    self?.refreshUI()
                }
                let others = accounts.filter { $0.provider.canTranscribe && $0.provider != .chatGPT }
                let services = chatGPTAccounts(among: accounts) + others.filter { $0.provider == .openRouter } + others.filter { $0.provider != .openRouter }
                let actions = services.map { account in
                    accountAction(account, isSelected: selection == .account(account)) { [weak self] in
                        if account.provider == .chatGPT, selection == .account(account) {
                            self?.signInAgainIfOver(account)
                        } else if accounts.contains(account), !account.isFormerChatGPTSignIn {
                            self?.confirm(account, for: .speech) { KeyboardPreferences.setTranscriptionAccountID(account.accountID) }
                        } else {
                            self?.signInToChatGPT(accountID: account.accountID.nilIfEmpty)
                        }
                    }
                }
                return [inlineMenu([system] + actions), inlineMenu([manageSubscriptionsAction()])]
            }

            /// ChatGPT can always be chosen: signed out here, or for somebody without an account, that signs in first.
            private func chatGPTAccounts(among signedIn: [KeyboardSubscriptionAccount]) -> [KeyboardSubscriptionAccount] {
                let known = SubscriptionAccountStore.shared.accounts.value.filter { $0.provider == KeyboardSubscriptionProvider.chatGPT.rawValue }
                guard !known.isEmpty else {
                    return [.init(accountID: "", provider: .chatGPT, displayName: KeyboardSubscriptionProvider.chatGPT.title, accountLabel: "", region: nil, models: [])]
                }
                return KeyboardSubscriptionScanner.accounts(for: known.map { ($0, .chatGPT) }).map { account in
                    signedIn.first { $0.accountID == account.accountID } ?? account
                }
            }

            private func textActionMenu() -> [UIMenuElement] {
                let accounts = signedInAccounts()
                let selected = KeyboardServiceSelection.textActionAccount(among: accounts)
                let services = accounts.map { account in
                    accountAction(account, isSelected: account == selected) { [weak self] in
                        self?.confirm(account, for: .text) { KeyboardPreferences.setTextActionAccount(.account(account.accountID)) }
                    }
                }
                return [inlineMenu(services), inlineMenu([manageSubscriptionsAction()])]
            }

            private func accountAction(_ account: KeyboardSubscriptionAccount, isSelected: Bool, handler: @escaping () -> Void) -> UIAction {
                UIAction(
                    title: account.displayName,
                    subtitle: account.displayName == account.provider.title ? account.accountLabel.nilIfEmpty : nil,
                    image: UIImage(systemName: "sparkles"),
                    state: isSelected ? .on : .off,
                ) { _ in handler() }
            }

            private func manageSubscriptionsAction() -> UIAction {
                menuAction("Manage Existing Subscriptions", icon: "person.crop.circle") { [weak self] in
                    self?.openSubscriptionsManagement()
                }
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
                    self.needsLegacySpeechAuthorization = await SystemSpeechFileTranscriber.needsPermission(for: SystemSpeechLanguages.candidates)
                    if self.needsLegacySpeechAuthorization {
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

            private func signedInAccounts() -> [KeyboardSubscriptionAccount] {
                let signedIn: [(ManagedModelFile, KeyboardSubscriptionProvider)] = SubscriptionAccountStore.shared.accounts.value.compactMap { file in
                    guard let provider = KeyboardSubscriptionProvider(rawValue: file.provider),
                          sessions.state(for: file.objectId) == .signedIn
                    else { return nil }
                    return (file, provider)
                }
                return KeyboardSubscriptionScanner.accounts(for: signedIn, isFormerChatGPTSignIn: sessions.isFormerChatGPTSignIn)
            }

            /// A service that was chosen before, or by default, waits here for the person to agree. People who do not
            /// use the keyboard are not asked.
            private func confirmPendingServices() {
                guard KeyboardSetupStatus.current().isKeyboardAdded, view.window != nil, presentedViewController == nil else { return }
                let accounts = signedInAccounts()
                if let id = KeyboardPreferences.transcriptionAccountID(),
                   let account = accounts.first(where: { $0.accountID.caseInsensitiveCompare(id) == .orderedSame }),
                   account.provider.canTranscribe, !KeyboardPreferences.hasAccepted(account.provider, for: .speech)
                {
                    confirm(account, for: .speech, onCancel: { KeyboardPreferences.setTranscriptionAccountID(nil) }) {}
                } else if let account = KeyboardServiceSelection.chosenTextActionAccount(among: accounts),
                          !KeyboardPreferences.hasAccepted(account.provider, for: .text)
                {
                    confirm(account, for: .text, onCancel: { KeyboardPreferences.setTextActionAccount(.none) }) {}
                }
            }

            /// Nothing changes, the consent included, unless the sign-in succeeds. An older one is replaced by it.
            private func signInToChatGPT(accountID: String?) {
                ask(.chatGPT, for: .speech) {
                    Task { @MainActor [weak self] in
                        guard let self, let signedIn = await SubscriptionAccountSource.shared.signIn(to: .chatGPT, accountID: accountID, from: self) else { return }
                        KeyboardPreferences.accept(.chatGPT, for: .speech)
                        KeyboardPreferences.setTranscriptionAccountID(signedIn.accountID)
                        refreshUI()
                        confirmPendingServices()
                    }
                }
            }

            /// The keyboard may know that ChatGPT takes the sign-in no longer when the app does not yet. A renewal tells.
            private func signInAgainIfOver(_ account: KeyboardSubscriptionAccount) {
                Task { @MainActor [weak self, sessions] in
                    do {
                        let token = try await sessions.accessToken(for: account.accountID)
                        _ = try await sessions.accessToken(for: account.accountID, replacing: token)
                    } catch SubscriptionError.signInExpired, SubscriptionError.signInRequired {
                        guard let self, viewIfLoaded?.window != nil else { return }
                        signInToChatGPT(accountID: account.accountID)
                    } catch {
                        // Without an answer the sign-in may be as good as before.
                    }
                }
            }

            /// Asks once per service and purpose, then runs `choose`.
            private func confirm(
                _ account: KeyboardSubscriptionAccount,
                for purpose: KeyboardPreferences.Purpose,
                onCancel: @escaping () -> Void = {},
                choose: @escaping () -> Void,
            ) {
                let finish: (@escaping () -> Void) -> Void = { [weak self] change in
                    change()
                    self?.refreshUI()
                    self?.confirmPendingServices()
                }
                ask(account.provider, for: purpose, onCancel: { finish(onCancel) }) {
                    finish {
                        KeyboardPreferences.accept(account.provider, for: purpose)
                        choose()
                    }
                }
            }

            /// Runs `onContinue` at once for a service the person agreed to before.
            private func ask(
                _ provider: KeyboardSubscriptionProvider,
                for purpose: KeyboardPreferences.Purpose,
                onCancel: @escaping () -> Void = {},
                onContinue: @escaping () -> Void,
            ) {
                guard !KeyboardPreferences.hasAccepted(provider, for: purpose) else { return onContinue() }
                let service = provider.title
                let alert = AlertViewController(
                    title: purpose == .speech ? "Send Recordings to \(service)" : "Send Text to \(service)",
                    message: purpose == .speech
                        ? "After you finish speaking, your recording is sent to \(service) to be turned into text. You can switch back to System Voice at any time."
                        : "When you tap Tidy or Translate, that text is sent to \(service).",
                ) { context in
                    context.addAction(title: "Cancel") {
                        context.dispose { onCancel() }
                    }
                    context.addAction(title: "Continue", attribute: .accent) {
                        context.dispose { onContinue() }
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
