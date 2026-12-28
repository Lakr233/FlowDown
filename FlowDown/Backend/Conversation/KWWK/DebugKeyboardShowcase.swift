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

        static var isEnabled: Bool {
            ProcessInfo.processInfo.environment[environmentKey] == "1"
        }

        static func handleIfEnabled(_ url: URL, source: FlowDownURLSource, presenter: UIViewController) -> Bool {
            guard isEnabled, source == .external, url.host()?.lowercased() == "debug-keyboard" else { return false }
            let stateName = url.pathComponents.dropFirst().first?.lowercased() ?? "ready"
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let forceCompact = components?.queryItems?.first(where: { $0.name == "compact" })?.value == "1"
            // Narrower phones than the simulators have.
            let width = components?.queryItems?.first(where: { $0.name == "width" })?.value.flatMap(Double.init)

            func topmostPresenter(from root: UIViewController) -> UIViewController {
                var host = root
                while let presented = host.presentedViewController, !presented.isBeingDismissed {
                    host = presented
                }
                return host
            }

            if let existing = activeController, existing.presentingViewController != nil {
                existing.width = width
                existing.apply(stateName: stateName, forceCompact: forceCompact)
                return true
            }
            let controller = DebugKeyboardShowcaseController(initialState: stateName, forceCompact: forceCompact)
            controller.width = width
            controller.modalPresentationStyle = .fullScreen
            activeController = controller
            topmostPresenter(from: presenter).present(controller, animated: false)
            return true
        }
    }

    private final class DebugKeyboardShowcaseController: UIViewController {
        private let keyboardView = FlowDownKeyboardView()
        private let composerLabel = UILabel()
        private let initialState: String
        private var forceCompact: Bool
        private lazy var keyboardWidth = keyboardView.widthAnchor.constraint(equalToConstant: 0)
        var width: Double? {
            didSet {
                keyboardWidth.constant = width ?? 0
                keyboardWidth.isActive = width != nil
            }
        }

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
            // The gray of the system keyboard.
            dockSpacer.backgroundColor = KeyboardPalette.dynamic(light: UIColor(white: 0.84, alpha: 1), dark: UIColor(white: 0.16, alpha: 1))

            keyboardView.translatesAutoresizingMaskIntoConstraints = false
            [composerCard, dockSpacer, keyboardView].forEach(view.addSubview)

            let fullWidth = keyboardView.widthAnchor.constraint(equalTo: view.widthAnchor)
            fullWidth.priority = .defaultHigh
            NSLayoutConstraint.activate([
                composerCard.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
                composerCard.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
                composerCard.bottomAnchor.constraint(equalTo: keyboardView.topAnchor, constant: -12),
                composerCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),

                composerLabel.topAnchor.constraint(equalTo: composerCard.topAnchor, constant: 12),
                composerLabel.leadingAnchor.constraint(equalTo: composerCard.leadingAnchor, constant: 14),
                composerLabel.trailingAnchor.constraint(equalTo: composerCard.trailingAnchor, constant: -14),
                composerLabel.bottomAnchor.constraint(equalTo: composerCard.bottomAnchor, constant: -12),

                keyboardView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                fullWidth,
                keyboardView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

                dockSpacer.topAnchor.constraint(equalTo: keyboardView.topAnchor),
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

            // Plain debug-only literals so check_translations.py never tracks debug showcase copy.
            var snapshot = KeyboardViewSnapshot()
            var hasText = false
            switch stateName {
            case "recording":
                snapshot.state = .recording
                snapshot.recordingSeconds = 5
                snapshot.audioLevel = 0.2
            case "transcribing": snapshot.state = .transcribing
            case "text":
                snapshot.canEdit = true
                hasText = true
            case "working":
                snapshot.state = .editing(.tidy)
                snapshot.canEdit = true
                hasText = true
            case "edited":
                snapshot.canEdit = true
                snapshot.canUndo = true
                hasText = true
            case "offline": snapshot.state = .retry(.offline)
            case "failed": snapshot.state = .retry(.failed)
            case "expired": snapshot.state = .retry(.signInExpired)
            case "refused": snapshot.state = .retry(.refused)
            case "unfinished": snapshot.state = .unfinished
            case "transcript": snapshot.state = .transcript
            case "choose-model":
                snapshot.notice = .chooseModel
                snapshot.canEdit = true
                hasText = true
            case "no-access": snapshot.state = .noFullAccess
            case "unavailable": snapshot.state = .unavailable
            default: break
            }
            composerLabel.text = hasText ? "Meet at 3 PM tomorrow to go through the new FlowDown keyboard once more. Wang, bring the test phone." : ""
            keyboardView.apply(snapshot: snapshot)
        }
    }
#endif
