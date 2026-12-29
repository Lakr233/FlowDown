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
                super.init(title: "FlowDown Keyboard")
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
                // The download goes on when this page is closed.
                Task { [weak self] in
                    await SystemSpeechFileTranscriber().prepare(SystemSpeechLanguages.candidates)
                    self?.refreshSpeechReadiness()
                }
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
                    value: textModelID().map(ModelManager.shared.modelName) ?? String(localized: "None"),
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

            /// System Voice, ChatGPT, and any other signed-in subscription that can turn speech into text.
            func speechMenu() -> [UIMenuElement] {
                let accounts = signedInAccounts()
                let selection = KeyboardServiceSelection.transcription(among: accounts)
                let system = menuAction("System Voice", icon: "mic", state: selection == .systemVoice ? .on : .off) { [weak self] in
                    KeyboardPreferences.setTranscriptionAccountID(nil)
                    self?.refreshUI()
                }
                let chatGPTActions = chatGPTAccounts(among: accounts).map { account in
                    UIAction(
                        title: account.displayName,
                        subtitle: account.menuSubtitle,
                        image: UIImage(systemName: "sparkles"),
                        state: selection == .account(account) ? .on : .off,
                    ) { [weak self] _ in
                        if selection == .account(account) {
                            self?.signInAgainIfOver(account)
                        } else if accounts.contains(account), !account.isFormerChatGPTSignIn {
                            self?.askForChatGPT { self?.transcribe(with: account.accountID, provider: .chatGPT) }
                        } else {
                            self?.signInToChatGPT(accountID: account.accountID.nilIfEmpty)
                        }
                    }
                }
                let otherActions = accounts
                    .filter { $0.provider != .chatGPT && $0.provider.canTranscribe }
                    .map { account in
                        UIAction(
                            title: account.displayName,
                            subtitle: account.menuSubtitle,
                            image: UIImage(systemName: "sparkles"),
                            state: selection == .account(account) ? .on : .off,
                        ) { [weak self] _ in
                            self?.ask(account.provider.rawValue, named: account.provider.title, for: .speech) {
                                self?.transcribe(with: account.accountID, provider: account.provider)
                            }
                        }
                    }
                let manage = menuAction("Manage Existing Subscriptions", icon: "person.crop.circle") { [weak self] in
                    self?.navigationController?.pushViewController(SettingController.SettingContent.ModelController(), animated: true)
                }
                return [inlineMenu([system] + chatGPTActions + otherActions), inlineMenu([manage])]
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

            /// The models of the chat's menu that the keyboard can use.
            func textActionMenu() -> [UIMenuElement] {
                let models = ModelManager.shared.buildModelSelectionMenu(currentSelection: textModelID(), presenter: self, forKeyboard: true) { [weak self] id in
                    self?.chooseTextModel(id)
                }
                let manage = menuAction("Manage Existing Subscriptions", icon: "person.crop.circle") { [weak self] in
                    self?.navigationController?.pushViewController(SettingController.SettingContent.ModelController(), animated: true)
                }
                return models + [inlineMenu([manage])]
            }

            /// What the keyboard uses, as `KeyboardServiceSelection.textModel()` finds it there.
            private func textModelID() -> ModelManager.ModelIdentifier? {
                let cloudModels = ModelManager.shared.cloudModels.value.map { CloudModelFile(cloudModel: $0) }
                if let chosen = KeyboardServiceSelection.chosenTextModel(among: signedInAccounts(), cloudModels: cloudModels) { return chosen.id }
                let isAppleAvailable = ModelManager.shared.appleIntelligenceEnabled && PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable
                return isAppleAvailable ? KeyboardTextModel.apple.id : nil
            }

            /// Apple Intelligence stays on the device. Everything else is asked about once per service.
            func chooseTextModel(_ id: ModelManager.ModelIdentifier) {
                let choose = { [weak self] in
                    KeyboardPreferences.setTextModelID(id)
                    self?.refreshUI()
                }
                guard let model = ModelManager.shared.cloudModel(identifier: id) else { return choose() }
                let provider = model.subscriptionProvider
                let name = provider?.title ?? model.inferenceHost.nilIfEmpty ?? model.modelDisplayName
                let service = provider?.rawValue ?? name
                ask(service, named: name, for: .text) {
                    KeyboardPreferences.accept(service, for: .text)
                    choose()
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

            private func askForChatGPT(onContinue: @escaping () -> Void) {
                ask(KeyboardSubscriptionProvider.chatGPT.rawValue, named: KeyboardSubscriptionProvider.chatGPT.title, for: .speech, onContinue: onContinue)
            }

            private func transcribe(with accountID: String, provider: KeyboardSubscriptionProvider) {
                KeyboardPreferences.accept(provider.rawValue, for: .speech)
                KeyboardPreferences.setTranscriptionAccountID(accountID)
                refreshUI()
            }

            /// Nothing changes, the consent included, unless the sign-in succeeds. An older one is replaced by it.
            private func signInToChatGPT(accountID: String?) {
                askForChatGPT {
                    Task { @MainActor [weak self] in
                        guard let self, let signedIn = await SubscriptionAccountSource.shared.signIn(to: .chatGPT, accountID: accountID, from: self) else { return }
                        transcribe(with: signedIn.accountID, provider: .chatGPT)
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

            /// Asks once per service and purpose. Runs `onContinue` at once for a service the person agreed to before.
            private func ask(
                _ service: String,
                named name: String,
                for purpose: KeyboardPreferences.Purpose,
                onContinue: @escaping () -> Void,
            ) {
                guard !KeyboardPreferences.hasAccepted(service, for: purpose) else { return onContinue() }
                let alert = AlertViewController(
                    title: purpose == .speech ? "Send Recordings to \(name)" : "Send Text to \(name)",
                    message: purpose == .speech
                        ? "After you finish speaking, your recording is sent to \(name) to be turned into text. You can switch back to System Voice at any time."
                        : "When you tap Tidy or Translate, that text is sent to \(name).",
                ) { context in
                    context.addAction(title: "Cancel") {
                        context.dispose {}
                    }
                    context.addAction(title: "Continue", attribute: .accent) {
                        context.dispose { onContinue() }
                    }
                }
                presentOnTop(alert, animated: true)
            }
        }
    }
#endif
