#if !targetEnvironment(macCatalyst)
    import AVFAudio
    import Combine
    import SnapKit
    import Speech
    import Storage
    import UIKit

    /// One-screen 3-step setup guide for enabling FlowDown Keyboard, styled after FlowDown's
    /// Welcome / iCloud Setup pages.
    final class KeyboardSetupGuideController: UIViewController {
        private var cancellables: Set<AnyCancellable> = []
        private var darwinObserver: FileProviderDarwinNotify.Observer?
        private var needsLegacySpeechAuthorization: Bool = {
            if #available(iOS 26.0, *) {
                return false
            }
            return true
        }()
        private var speechReadinessTask: Task<Void, Never>?

        private var micStepRow: KeyboardSetupStepRow!
        private var addKeyboardStepRow: KeyboardSetupStepRow!
        private var fullAccessStepRow: KeyboardSetupStepRow!

        deinit {
            speechReadinessTask?.cancel()
        }

        init() {
            super.init(nibName: nil, bundle: nil)
            title = String(localized: "Enable Keyboard")
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = WelcomeFlow.groupedBackground
            view.tintColor = .accent
            navigationItem.largeTitleDisplayMode = .never

            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = 18

            stack.addArrangedSubview(makeHeroView())
            stack.addArrangedSubview(makeStepCard())

            let noteLabel = UILabel()
            noteLabel.text = String(localized: "Even without Full Access, FlowDown Keyboard keeps all basic editing keys available so typing is never blocked.")
            noteLabel.font = .preferredFont(forTextStyle: .footnote)
            noteLabel.textColor = .secondaryLabel
            noteLabel.textAlignment = .center
            noteLabel.numberOfLines = 0
            stack.addArrangedSubview(noteLabel)

            let actionBar = WelcomeActionBar(
                title: String(localized: "Open System Settings"),
                secondaryTitle: String(localized: "Done"),
                action: { [weak self] in self?.openSystemSettings() },
                secondaryAction: { [weak self] in self?.closeGuide() },
            )

            installWelcomeScrollPage(
                body: stack,
                actionBar: actionBar,
                insets: UIEdgeInsets(top: 12, left: 20, bottom: 24, right: 20),
                useSafeAreaOnIOS: true,
            )

            NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
                .ensureMainThread()
                .sink { [weak self] _ in self?.refreshStepStates() }
                .store(in: &cancellables)

            darwinObserver = FileProviderDarwinNotify.Observer(name: AppGroup.keyboardSettingsDidChangeNotification) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshStepStates()
                }
            }

            refreshStepStates()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            refreshStepStates()
        }

        private func makeHeroView() -> UIView {
            let container = UIView()

            let badge = UIView()
            badge.backgroundColor = KeyboardPalette.accentSoft
            badge.layer.cornerRadius = 16
            badge.layer.cornerCurve = .continuous

            let icon = UIImageView(image: UIImage(
                systemName: "mic.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .medium),
            ))
            icon.tintColor = .accent
            icon.contentMode = .scaleAspectFit
            badge.addSubview(icon)
            icon.snp.makeConstraints { $0.center.equalToSuperview() }

            let titleLabel = UILabel()
            titleLabel.text = String(localized: "Enable FlowDown Keyboard")
            titleLabel.font = .systemFont(ofSize: 24, weight: .bold)
            titleLabel.textColor = .label
            titleLabel.textAlignment = .center
            titleLabel.numberOfLines = 0

            let subtitleLabel = UILabel()
            subtitleLabel.text = String(localized: "Complete these three steps to dictate directly inside any app without switching away.")
            subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
            subtitleLabel.textColor = .secondaryLabel
            subtitleLabel.textAlignment = .center
            subtitleLabel.numberOfLines = 0

            [badge, titleLabel, subtitleLabel].forEach(container.addSubview)
            badge.snp.makeConstraints { make in
                make.top.equalToSuperview().offset(2)
                make.centerX.equalToSuperview()
                make.width.height.equalTo(58)
            }
            titleLabel.snp.makeConstraints { make in
                make.top.equalTo(badge.snp.bottom).offset(10)
                make.leading.trailing.equalToSuperview().inset(8)
            }
            subtitleLabel.snp.makeConstraints { make in
                make.top.equalTo(titleLabel.snp.bottom).offset(5)
                make.leading.trailing.equalToSuperview().inset(8)
                make.bottom.equalToSuperview().offset(-2)
            }

            return container
        }

        private func makeStepCard() -> UIView {
            let card = UIView()
            card.backgroundColor = .secondarySystemGroupedBackground
            card.layer.cornerRadius = 22
            card.layer.cornerCurve = .continuous
            card.clipsToBounds = true

            micStepRow = KeyboardSetupStepRow(
                stepNumber: 1,
                title: String(localized: "Allow Microphone Access"),
                detail: String(localized: "Authorize microphone access once in FlowDown to dictate on demand inside the keyboard."),
            ) { [weak self] in
                self?.requestVoicePermissions()
            }

            addKeyboardStepRow = KeyboardSetupStepRow(
                stepNumber: 2,
                title: String(localized: "Add FlowDown Keyboard in Settings"),
                detail: String(localized: "Open Settings > General > Keyboard > Keyboards > Add New Keyboard and select FlowDown."),
            ) { [weak self] in
                self?.openSystemSettings()
            }

            fullAccessStepRow = KeyboardSetupStepRow(
                stepNumber: 3,
                title: String(localized: "Enable Allow Full Access"),
                detail: String(localized: "Required to capture voice inline and read your chosen subscription credentials. Speech is sent only to your chosen provider."),
            ) { [weak self] in
                self?.openSystemSettings()
            }

            let sep1 = makeDivider()
            let sep2 = makeDivider()

            let stack = UIStackView(arrangedSubviews: [micStepRow, sep1, addKeyboardStepRow, sep2, fullAccessStepRow])
            stack.axis = .vertical
            stack.spacing = 0
            card.addSubview(stack)
            stack.snp.makeConstraints { $0.edges.equalToSuperview() }
            return card
        }

        private func makeDivider() -> UIView {
            let holder = UIView()
            let line = UIView()
            line.backgroundColor = .separator
            holder.addSubview(line)
            line.snp.makeConstraints { make in
                make.top.bottom.trailing.equalToSuperview()
                make.leading.equalToSuperview().offset(58)
                make.height.equalTo(0.5)
            }
            return holder
        }

        private func refreshStepStates() {
            let status = KeyboardSetupStatus.current()
            let speechAuthorized = SFSpeechRecognizer.authorizationStatus() == .authorized
            let voiceAuthorized = status.isMicrophoneAuthorized && (!needsLegacySpeechAuthorization || speechAuthorized)
            micStepRow.update(
                isDone: voiceAuthorized,
                tagText: voiceAuthorized ? String(localized: "Granted") : String(localized: "Authorize"),
            )
            addKeyboardStepRow.update(
                isDone: status.isKeyboardAdded,
                tagText: status.isKeyboardAdded ? String(localized: "Added") : String(localized: "Pending"),
            )
            fullAccessStepRow.update(
                isDone: status.hasFullAccess,
                tagText: status.hasFullAccess ? String(localized: "Enabled") : String(localized: "Pending"),
            )

            speechReadinessTask?.cancel()
            speechReadinessTask = Task { @MainActor [weak self] in
                let modernReady = await Self.isModernSpeechAnalyzerReady()
                guard !Task.isCancelled, let self else { return }
                let nextNeedsLegacy = !modernReady
                guard nextNeedsLegacy != self.needsLegacySpeechAuthorization else { return }
                self.needsLegacySpeechAuthorization = nextNeedsLegacy
                let updatedStatus = KeyboardSetupStatus.current()
                let updatedVoiceAuthorized = updatedStatus.isMicrophoneAuthorized
                    && (!nextNeedsLegacy || SFSpeechRecognizer.authorizationStatus() == .authorized)
                self.micStepRow.update(
                    isDone: updatedVoiceAuthorized,
                    tagText: updatedVoiceAuthorized ? String(localized: "Granted") : String(localized: "Authorize"),
                )
            }
        }

        private func requestVoicePermissions() {
            let currentMic = AVAudioApplication.shared.recordPermission
            if currentMic == .denied {
                openSystemSettings()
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
                    self.refreshStepStates()
                    return
                }
                let modernReady = await Self.isModernSpeechAnalyzerReady()
                self.needsLegacySpeechAuthorization = !modernReady
                if !modernReady {
                    let speechStatus = SFSpeechRecognizer.authorizationStatus()
                    if speechStatus == .denied || speechStatus == .restricted {
                        self.refreshStepStates()
                        self.openSystemSettings()
                        return
                    }
                    if speechStatus == .notDetermined {
                        await withCheckedContinuation { continuation in
                            SFSpeechRecognizer.requestAuthorization { _ in
                                continuation.resume()
                            }
                        }
                    }
                }
                self.refreshStepStates()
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

        private func openSystemSettings() {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        }

        private func closeGuide() {
            if let nav = navigationController, nav.viewControllers.count > 1 {
                nav.popViewController(animated: true)
            } else {
                dismiss(animated: true)
            }
        }
    }

    private final class KeyboardSetupStepRow: UIControl {
        private let numBadge = UILabel()
        private let tagLabel = UILabel()
        private let onTap: () -> Void

        init(stepNumber: Int, title: String, detail: String, onTap: @escaping () -> Void) {
            self.onTap = onTap
            super.init(frame: .zero)
            addTarget(self, action: #selector(handleTap), for: .touchUpInside)

            numBadge.text = "\(stepNumber)"
            numBadge.font = .systemFont(ofSize: 13, weight: .bold)
            numBadge.textAlignment = .center
            numBadge.layer.cornerRadius = 12
            numBadge.clipsToBounds = true
            numBadge.isUserInteractionEnabled = false

            let titleLabel = UILabel()
            titleLabel.text = title
            titleLabel.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .semibold)
            titleLabel.textColor = .label
            titleLabel.numberOfLines = 0
            titleLabel.isUserInteractionEnabled = false

            let detailLabel = UILabel()
            detailLabel.text = detail
            detailLabel.font = .preferredFont(forTextStyle: .footnote)
            detailLabel.textColor = .secondaryLabel
            detailLabel.numberOfLines = 0
            detailLabel.isUserInteractionEnabled = false

            let textStack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
            textStack.axis = .vertical
            textStack.spacing = 3
            textStack.isUserInteractionEnabled = false

            tagLabel.font = .systemFont(ofSize: 12, weight: .semibold)
            tagLabel.textAlignment = .center
            tagLabel.layer.cornerRadius = 11
            tagLabel.clipsToBounds = true
            tagLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            tagLabel.setContentHuggingPriority(.required, for: .horizontal)
            tagLabel.isUserInteractionEnabled = false

            [numBadge, textStack, tagLabel].forEach(addSubview)
            numBadge.snp.makeConstraints { make in
                make.leading.equalToSuperview().offset(16)
                make.top.equalToSuperview().offset(13)
                make.width.height.equalTo(24)
            }
            tagLabel.snp.makeConstraints { make in
                make.trailing.equalToSuperview().offset(-16)
                make.top.equalToSuperview().offset(13)
                make.height.equalTo(22)
            }
            textStack.snp.makeConstraints { make in
                make.leading.equalTo(numBadge.snp.trailing).offset(12)
                make.trailing.equalTo(tagLabel.snp.leading).offset(-10)
                make.top.equalToSuperview().offset(12)
                make.bottom.equalToSuperview().offset(-12)
            }

            isAccessibilityElement = true
            accessibilityTraits = .button
            accessibilityLabel = "\(stepNumber). \(title). \(detail)"
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        func update(isDone: Bool, tagText: String) {
            if isDone {
                numBadge.backgroundColor = .accent
                numBadge.textColor = .white
                tagLabel.backgroundColor = .clear
                tagLabel.textColor = KeyboardPalette.accentInk
                tagLabel.text = tagText
            } else {
                numBadge.backgroundColor = .secondarySystemFill
                numBadge.textColor = .secondaryLabel
                tagLabel.backgroundColor = KeyboardPalette.accentSoft
                tagLabel.textColor = KeyboardPalette.accentInk
                tagLabel.text = "  \(tagText)  "
            }
        }

        @objc private func handleTap() {
            onTap()
        }
    }
#endif
