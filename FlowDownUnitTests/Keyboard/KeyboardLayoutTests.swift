@testable import FlowDown
import Foundation
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct KeyboardLayoutTests {
    private nonisolated static let languages = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"]

    /// Everything the keyboard can show.
    private static let snapshots: [KeyboardViewSnapshot] = {
        let states: [KeyboardVisualState] = [
            .ready, .recording, .transcribing, .editing(.tidy), .editing(.translate),
            .retry(.offline), .retry(.timedOut), .retry(.signInExpired), .retry(.usageLimit), .retry(.nothingHeard), .retry(.speechNotAllowed), .retry(.failed),
            .unfinished, .transcript, .noFullAccess, .unavailable,
        ]
        let notices: [KeyboardNotice?] = [
            nil, .nothingHeard, .chooseModel, .speechNotAllowed,
            .editFailed(.tidy, .offline), .editFailed(.tidy, .signInExpired), .editFailed(.translate, .usageLimit), .editFailed(.tidy, .failed),
        ]
        return states.map { KeyboardViewSnapshot(state: $0, recordingSeconds: 75, audioLevel: 1) }
            + notices.map { KeyboardViewSnapshot(notice: $0, canEdit: true) }
            + notices.map { KeyboardViewSnapshot(notice: $0, canEdit: true, canUndo: true) }
    }()

    private static let captions = [
        "Nothing was heard. Tap to try again.",
        "No network. Tap to try again.",
        "Transcription failed. Tap to try again.",
        "Your last recording is not transcribed yet. Tap to continue.",
        "Your recording is ready. Tap to insert.",
        "Sign-in has expired. Tap to open FlowDown.",
        "The usage limit has been reached.",
        "The text could not be processed.",
        "Choose a model for text actions. Tap to open Settings.",
        "Allow Full Access to speak. Tap to open Settings.",
        "Allow Speech Recognition to speak. Tap to open Settings.",
        "Recording is unavailable here. Tap to record in FlowDown.",
    ]

    /// A keyboard at the bottom of a screen, 375 pt wide or in landscape.
    @MainActor
    private struct Screen {
        let host: UIView
        let keyboard: FlowDownKeyboardView

        init(isCompact: Bool = false) {
            host = UIView(frame: CGRect(x: 0, y: 0, width: isCompact ? 667 : 375, height: 600))
            keyboard = FlowDownKeyboardView()
            keyboard.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(keyboard)
            NSLayoutConstraint.activate([
                keyboard.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                keyboard.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                keyboard.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])
            keyboard.updateCompactHeight(isCompact)
            layOut()
        }

        var keys: [UIView] { [keyboard.nextKeyboardKey, keyboard.spaceKey, keyboard.deleteKey, keyboard.returnKey] }

        func circle() throws -> CGRect {
            try frame(of: #require(keyboard.stageForAccessibility.subviews.first { $0.backgroundColor == KeyboardPalette.accent }))
        }

        func layOut() {
            host.setNeedsLayout()
            host.layoutIfNeeded()
        }

        func show(_ snapshot: KeyboardViewSnapshot) {
            keyboard.apply(snapshot: snapshot)
            layOut()
        }

        func frame(of view: UIView) -> CGRect {
            view.convert(view.bounds, to: keyboard)
        }

        func isShown(_ view: UIView) -> Bool {
            sequence(first: view, next: \.superview).prefix { $0 !== host }.allSatisfy { !$0.isHidden && $0.alpha > 0 }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func `Nothing moves in any state`(isCompact: Bool, hasGlobe: Bool) throws {
        let screen = Screen(isCompact: isCompact)
        let height: CGFloat = isCompact ? 216 : 272
        screen.show(KeyboardViewSnapshot(needsInputModeSwitchKey: hasGlobe))
        let circle = try screen.circle()
        let captionCenter = screen.frame(of: screen.keyboard.caption).midY
        let keys = screen.keys.map(screen.frame(of:))

        #expect(circle.width == (isCompact ? 62 : 76))
        #expect(abs(circle.midX - screen.keyboard.bounds.midX) < 0.5)
        #expect(screen.isShown(screen.keyboard.nextKeyboardKey) == hasGlobe)

        for var snapshot in Self.snapshots {
            snapshot.needsInputModeSwitchKey = hasGlobe
            screen.show(snapshot)
            #expect(screen.keyboard.bounds.height == height, "\(snapshot)")
            #expect(screen.keyboard.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height == height, "\(snapshot)")
            #expect(try screen.circle() == circle, "\(snapshot)")
            // The text is centred on whole pixels.
            #expect(abs(screen.frame(of: screen.keyboard.caption).midY - captionCenter) < 0.5, "\(snapshot)")
            #expect(screen.keys.map(screen.frame(of:)) == keys, "\(snapshot)")
        }
    }

    @Test
    func `The system keyboard shows through`() {
        let screen = Screen()
        for snapshot in Self.snapshots {
            screen.show(snapshot)
            for view in [screen.keyboard as UIView] + screen.keyboard.subviews {
                #expect(view.backgroundColor == nil || view.backgroundColor == .clear)
            }
        }
    }

    @Test
    func `The first row shows only what can be used`() {
        let screen = Screen()
        let keyboard = screen.keyboard
        func shown(_ snapshot: KeyboardViewSnapshot) -> [UIButton] {
            screen.show(snapshot)
            return [keyboard.cancelButton, keyboard.tidyButton, keyboard.translateButton, keyboard.undoButton].filter(screen.isShown)
        }

        #expect(shown(KeyboardViewSnapshot()).isEmpty)
        #expect(shown(KeyboardViewSnapshot(state: .noFullAccess, canEdit: true)).isEmpty)
        for state in [KeyboardVisualState.recording, .transcribing, .retry(.offline), .unfinished] {
            #expect(shown(KeyboardViewSnapshot(state: state, canEdit: true, canUndo: true)) == [keyboard.cancelButton])
        }

        let actions = [keyboard.tidyButton, keyboard.translateButton]
        #expect(shown(KeyboardViewSnapshot(canEdit: true)) == actions)
        #expect(abs(keyboard.tidyButton.bounds.width - keyboard.translateButton.bounds.width) < 0.5)
        #expect(actions.map(\.isEnabled) == [true, true])

        #expect(shown(KeyboardViewSnapshot(canEdit: true, canUndo: true)) == actions + [keyboard.undoButton])
        #expect(Set((actions + [keyboard.undoButton]).map(\.bounds.width)) == [117])

        #expect(shown(KeyboardViewSnapshot(state: .editing(.tidy), canEdit: true, canUndo: true)) == actions)
        #expect(actions.map(\.isEnabled) == [false, false])
    }

    @Test
    func `Keys wait while the keyboard is busy`() {
        let screen = Screen()
        for snapshot in Self.snapshots {
            screen.show(snapshot)
            let isBusy = switch snapshot.state {
            case .recording, .transcribing, .editing: true
            default: false
            }
            for key in [screen.keyboard.spaceKey, screen.keyboard.deleteKey, screen.keyboard.returnKey] {
                #expect(key.isEnabled == !isBusy, "\(snapshot)")
            }
            #expect(screen.keyboard.nextKeyboardKey.isEnabled)
        }
    }

    @Test
    func `VoiceOver reads what can be done and does it`() {
        let screen = Screen()
        let stage = screen.keyboard.stageForAccessibility
        func label(_ snapshot: KeyboardViewSnapshot) -> String? {
            screen.show(snapshot)
            return stage.accessibilityLabel
        }
        #expect(label(KeyboardViewSnapshot()) == String(localized: "Tap or hold to speak"))
        #expect(label(KeyboardViewSnapshot(state: .recording, recordingSeconds: 65)) == String(localized: "Tap to finish"))
        #expect(stage.accessibilityValue == "1:05")
        #expect(screen.keyboard.caption.text == "1:05")
        #expect(label(KeyboardViewSnapshot(state: .transcribing)) == String(localized: "Transcribing…"))
        #expect(screen.keyboard.caption.text == nil)
        #expect(label(KeyboardViewSnapshot(state: .retry(.offline))) == String(localized: "No network. Tap to try again."))

        var activations = 0
        screen.keyboard.callbacks.onActivate = { activations += 1 }
        #expect(stage.accessibilityActivate())
        #expect(activations == 1)
    }

    @Test
    func `The list of captions is complete`() {
        let shown = Set(Self.snapshots.filter { $0.state != .recording }.compactMap(\.caption))
        #expect(shown == Set(Self.captions.map { Bundle.main.localizedString(forKey: $0, value: nil, table: nil) }))
    }

    @Test(arguments: languages, [false, true])
    func `Every text fits`(language: String, isCompact: Bool) throws {
        let screen = Screen(isCompact: isCompact)
        let caption = screen.keyboard.caption
        let font = try #require(caption.font)
        screen.show(KeyboardViewSnapshot(canEdit: true, canUndo: true))
        let circle = try screen.circle()
        let keysTop = screen.frame(of: screen.keyboard.spaceKey).minY
        var sources = [Bundle.main]
        #if !targetEnvironment(macCatalyst)
            let extensionURL = try #require(Bundle.main.builtInPlugInsURL?.appendingPathComponent("FlowDownKeyboard.appex"))
            try sources.append(#require(Bundle(url: extensionURL)))
        #endif

        for source in sources {
            let bundle = try #require(source.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
            func localized(_ key: String) -> String { bundle.localizedString(forKey: key, value: "MISSING", table: nil) }

            for key in Self.captions {
                let text = localized(key)
                #expect(text != "MISSING", "\(key)")
                // The second font is the largest one the keyboard uses.
                for font in [font, .monospacedDigitSystemFont(ofSize: 15, weight: .regular)] {
                    func height(width: CGFloat) -> CGFloat {
                        text.boundingRect(
                            with: CGSize(width: width, height: .greatestFiniteMagnitude),
                            options: .usesLineFragmentOrigin,
                            attributes: [.font: font],
                            context: nil,
                        ).height
                    }
                    #expect(height(width: caption.bounds.width) <= height(width: .greatestFiniteMagnitude) * 2 + 1, "\(font.pointSize) pt: \(text)")
                }
                caption.text = text
                screen.layOut()
                #expect(screen.frame(of: caption).minY >= circle.maxY, "\(text)")
                #expect(screen.frame(of: caption).maxY <= keysTop, "\(text)")
            }

            for (button, key) in [(screen.keyboard.tidyButton, "Tidy"), (screen.keyboard.translateButton, "Translate"), (screen.keyboard.undoButton, "Undo")] {
                let title = localized(key)
                #expect(title != "MISSING", "\(key)")
                let width = try title.size(withAttributes: [.font: #require(button.titleLabel?.font)]).width
                #expect(width * 0.75 <= button.bounds.width - 8, "\(title)")
            }
        }
    }
}
