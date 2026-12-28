#if DEBUG && !targetEnvironment(macCatalyst)
    import Foundation
    import Storage
    import UIKit

    /// Debug-only simulator verification harness for visually inspecting every state of `FlowDownKeyboardView`
    /// on a real iOS Simulator. Completely compiled out of Release builds and inert unless launched with
    /// `FLOWDOWN_DEBUG_KEYBOARD_PREVIEW=1`.
    @MainActor
    enum DebugKeyboardShowcase {
        static let environmentKey = "FLOWDOWN_DEBUG_KEYBOARD_PREVIEW"
        private static weak var activeController: DebugKeyboardShowcaseController?
        private static weak var activeGuideController: UINavigationController?

        static var isEnabled: Bool {
            ProcessInfo.processInfo.environment[environmentKey] == "1"
        }

        static func handleIfEnabled(_ url: URL, source: FlowDownURLSource, presenter: UIViewController) -> Bool {
            guard isEnabled, source == .external, url.host()?.lowercased() == "debug-keyboard" else { return false }
            let stateName = url.pathComponents.dropFirst().first?.lowercased() ?? "ready"
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let forceCompact = components?.queryItems?.first(where: { $0.name == "compact" })?.value == "1"

            func topmostPresenter(from root: UIViewController) -> UIViewController {
                var host = root
                while let presented = host.presentedViewController, !presented.isBeingDismissed {
                    host = presented
                }
                return host
            }

            if stateName == "setup_guide" || stateName == "setup-guide" {
                let presentGuide = {
                    if let existingGuide = activeGuideController, existingGuide.presentingViewController != nil {
                        return
                    }
                    let guideNav = UINavigationController(rootViewController: KeyboardSetupGuideController())
                    guideNav.modalPresentationStyle = .fullScreen
                    activeGuideController = guideNav
                    topmostPresenter(from: presenter).present(guideNav, animated: false)
                }
                if let existing = activeController, existing.presentingViewController != nil {
                    activeController = nil
                    existing.dismiss(animated: false, completion: presentGuide)
                } else {
                    activeController = nil
                    presentGuide()
                }
                return true
            }

            let presentShowcase = {
                if let existing = activeController, existing.presentingViewController != nil {
                    existing.apply(stateName: stateName, forceCompact: forceCompact)
                    return
                }
                let controller = DebugKeyboardShowcaseController(initialState: stateName, forceCompact: forceCompact)
                controller.modalPresentationStyle = .fullScreen
                activeController = controller
                topmostPresenter(from: presenter).present(controller, animated: false)
            }
            if let existingGuide = activeGuideController, existingGuide.presentingViewController != nil {
                activeGuideController = nil
                existingGuide.dismiss(animated: false, completion: presentShowcase)
            } else {
                activeGuideController = nil
                presentShowcase()
            }
            return true
        }
    }

    private final class DebugKeyboardShowcaseController: UIViewController {
        private let keyboardView = FlowDownKeyboardView()
        private let composerLabel = UILabel()
        private let initialState: String
        private var forceCompact: Bool

        init(initialState: String, forceCompact: Bool) {
            self.initialState = initialState
            self.forceCompact = forceCompact
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemGroupedBackground

            let composerCard = UIView()
            composerCard.translatesAutoresizingMaskIntoConstraints = false
            composerCard.backgroundColor = .secondarySystemGroupedBackground
            composerCard.layer.cornerRadius = 18

            composerLabel.translatesAutoresizingMaskIntoConstraints = false
            composerLabel.font = .preferredFont(forTextStyle: .body)
            composerLabel.textColor = .label
            composerLabel.numberOfLines = 4
            composerCard.addSubview(composerLabel)

            let dockSpacer = UIView()
            dockSpacer.translatesAutoresizingMaskIntoConstraints = false
            dockSpacer.backgroundColor = KeyboardPalette.background

            keyboardView.translatesAutoresizingMaskIntoConstraints = false
            [composerCard, keyboardView, dockSpacer].forEach(view.addSubview)

            NSLayoutConstraint.activate([
                composerCard.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
                composerCard.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
                composerCard.bottomAnchor.constraint(equalTo: keyboardView.topAnchor, constant: -12),
                composerCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),

                composerLabel.topAnchor.constraint(equalTo: composerCard.topAnchor, constant: 12),
                composerLabel.leadingAnchor.constraint(equalTo: composerCard.leadingAnchor, constant: 14),
                composerLabel.trailingAnchor.constraint(equalTo: composerCard.trailingAnchor, constant: -14),
                composerLabel.bottomAnchor.constraint(equalTo: composerCard.bottomAnchor, constant: -12),

                keyboardView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                keyboardView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                keyboardView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

                dockSpacer.topAnchor.constraint(equalTo: keyboardView.bottomAnchor),
                dockSpacer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                dockSpacer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                dockSpacer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])

            apply(stateName: initialState, forceCompact: forceCompact)
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if traitCollection.verticalSizeClass != previousTraitCollection?.verticalSizeClass {
                keyboardView.updateCompactHeight(forceCompact || traitCollection.verticalSizeClass == .compact)
            }
        }

        func apply(stateName: String, forceCompact: Bool = false) {
            self.forceCompact = forceCompact
            keyboardView.updateCompactHeight(forceCompact || traitCollection.verticalSizeClass == .compact)

            let claude = KeyboardSubscriptionAccount(
                accountID: "preview-claude",
                provider: .claude,
                displayName: "Claude",
                accountLabel: "user@example.com",
                region: nil,
                models: [],
                processingMode: .textPolish,
            )
            let chatGPT = KeyboardSubscriptionAccount(
                accountID: "preview-chatgpt",
                provider: .chatGPT,
                displayName: "ChatGPT",
                accountLabel: "user@example.com",
                region: nil,
                models: [],
                processingMode: .textPolish,
            )
            let ultra = KeyboardSubscriptionAccount(
                accountID: "preview-ultra",
                provider: .googleAIUltra,
                displayName: "Google AI Ultra",
                accountLabel: "user@example.com",
                region: nil,
                models: [],
                processingMode: .nativeAudio,
            )
            let options: [KeyboardSubscriptionOption] = [
                .systemVoice,
                .subscription(claude),
                .subscription(chatGPT),
                .subscription(ultra),
            ]

            var snap = KeyboardViewSnapshot()
            snap.availableOptions = options
            snap.selectedOption = .subscription(claude)
            snap.returnKeyType = .send

            // Plain debug-only literals so check_translations.py never tracks debug showcase copy.
            let sampleDraft = "Move the 3 PM voice keyboard review to 4:30 PM and remind the team to test latency on device."
            let sampleStable = "Move the 3 PM voice keyboard review to 4:30 PM, "
            let sampleVolatile = "and remind the team to test latency on device"

            switch stateName {
            case "recording":
                snap.visualState = .recording
                snap.stableTranscript = sampleStable
                snap.volatileTranscript = sampleVolatile
                snap.recordingSeconds = 4
                snap.audioLevel = 0.72
                composerLabel.text = ""
            case "polishing":
                snap.visualState = .polishing
                snap.stableTranscript = sampleDraft
                composerLabel.text = ""
            case "done":
                snap.visualState = .done
                snap.hasDocumentText = true
                snap.lastInsertion = KeyboardLastInsertion(
                    rawText: sampleStable + sampleVolatile,
                    polishedText: sampleDraft,
                    subscriptionName: "Claude",
                    isShowingRaw: false,
                )
                composerLabel.text = sampleDraft
            case "drawer":
                snap.visualState = .ready
                snap.isSubscriptionDrawerOpen = true
                composerLabel.text = ""
            case "drawer_consent", "drawer-consent", "kb_drawer_consent":
                snap.visualState = .ready
                snap.selectedOption = .systemVoice
                snap.isSubscriptionDrawerOpen = true
                snap.pendingCloudDisclosureAccount = claude
                composerLabel.text = ""
            case "noaccess":
                snap.visualState = .noaccess
                snap.selectedOption = .systemVoice
                composerLabel.text = ""
            case "fallback":
                snap.visualState = .fallback
                snap.fallbackReason = .lockdownOrUnavailable
                composerLabel.text = ""
            case "recover":
                snap.visualState = .recover
                snap.recoveryDraft = KeyboardRecoveryDraft(
                    text: sampleDraft,
                    createdAt: .now,
                    source: .interruptedRecording,
                    wavFileName: "recovery.wav",
                )
                composerLabel.text = ""
            default:
                snap.visualState = .ready
                snap.selectedOption = .systemVoice
                composerLabel.text = ""
            }

            keyboardView.apply(snapshot: snap)
        }
    }
#endif
