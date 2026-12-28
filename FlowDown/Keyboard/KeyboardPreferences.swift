import AVFAudio
import Foundation
import Storage
import UIKit

/// Single shared keyboard preference store backed by the App Group `UserDefaults(suiteName: "group.wiki.qaq")`.
/// Stores who transcribes, who handles Tidy and Translate, which services may receive what, and whether the
/// keyboard has been seen with Full Access.
enum KeyboardPreferences {
    static let keyboardBundleIdentifier = "wiki.qaq.flow.FlowDownKeyboard"

    static let transcriptionAccountIDKey = "Keyboard.TranscriptionAccountID"
    static let textActionAccountIDKey = "Keyboard.TextActionAccountID"
    static let acceptedServicesKey = "Keyboard.AcceptedServices"
    /// Up to build 723 one subscription did everything, after one consent for all of them.
    static let formerAccountIDKey = "Keyboard.SelectedSubscriptionAccountID"
    static let formerConsentKey = "Keyboard.CloudDisclosureAccepted"
    static let lastKnownFullAccessKey = "Keyboard.LastKnownHasFullAccess"
    static let lastActiveTimestampKey = "Keyboard.LastActiveTimestamp"
    static let speechHintShownKey = "Keyboard.SpeechRecognitionHintShown"

    static let allKeys: [String] = [
        transcriptionAccountIDKey,
        textActionAccountIDKey,
        acceptedServicesKey,
        formerAccountIDKey,
        formerConsentKey,
        lastKnownFullAccessKey,
        lastActiveTimestampKey,
        speechHintShownKey,
    ]

    /// What a service receives. Each is agreed to separately.
    enum Purpose: String, CaseIterable, Sendable {
        case speech
        case text
    }

    enum TextActionAccount: Equatable, Sendable {
        /// Nothing was chosen yet: the first signed-in subscription.
        case automatic
        case none
        case account(String)
    }

    /// `nil` is System Voice.
    static func transcriptionAccountID(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> String? {
        guard let id = defaults?.string(forKey: transcriptionAccountIDKey), !id.isEmpty else { return nil }
        return id
    }

    static func setTranscriptionAccountID(_ id: String?, in defaults: UserDefaults? = AppGroup.sharedDefaults) {
        defaults?.set(id, forKey: transcriptionAccountIDKey)
        defaults?.removeObject(forKey: formerAccountIDKey)
        postChange()
    }

    static func textActionAccount(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> TextActionAccount {
        guard let id = defaults?.string(forKey: textActionAccountIDKey) else { return .automatic }
        return id.isEmpty ? .none : .account(id)
    }

    static func setTextActionAccount(_ account: TextActionAccount, in defaults: UserDefaults? = AppGroup.sharedDefaults) {
        switch account {
        case .automatic: defaults?.removeObject(forKey: textActionAccountIDKey)
        case .none: defaults?.set("", forKey: textActionAccountIDKey)
        case let .account(id): defaults?.set(id, forKey: textActionAccountIDKey)
        }
        defaults?.removeObject(forKey: formerAccountIDKey)
        postChange()
    }

    static func hasAccepted(
        _ provider: KeyboardSubscriptionProvider,
        for purpose: Purpose,
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) -> Bool {
        defaults?.stringArray(forKey: acceptedServicesKey)?.contains(acceptedValue(provider, purpose)) ?? false
    }

    static func accept(
        _ provider: KeyboardSubscriptionProvider,
        for purpose: Purpose,
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) {
        guard let defaults, !hasAccepted(provider, for: purpose, in: defaults) else { return }
        let accepted = defaults.stringArray(forKey: acceptedServicesKey) ?? []
        defaults.set(accepted + [acceptedValue(provider, purpose)], forKey: acceptedServicesKey)
        postChange()
    }

    private static func acceptedValue(_ provider: KeyboardSubscriptionProvider, _ purpose: Purpose) -> String {
        "\(purpose.rawValue):\(provider.rawValue)"
    }

    /// The one subscription of build 723 and earlier keeps handling text, and speech when it can transcribe.
    /// Nothing is sent before the person agrees to the new description in Settings.
    static func migrateFormerSelection(
        accounts: [(id: String, provider: KeyboardSubscriptionProvider)],
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) {
        guard let defaults, let former = defaults.string(forKey: formerAccountIDKey), !former.isEmpty,
              let account = accounts.first(where: { $0.id.caseInsensitiveCompare(former) == .orderedSame })
        else { return }
        // ChatGPT was chosen for its text then.
        if account.provider.canTranscribe, account.provider != .chatGPT { defaults.set(account.id, forKey: transcriptionAccountIDKey) }
        defaults.set(account.id, forKey: textActionAccountIDKey)
        defaults.removeObject(forKey: formerAccountIDKey)
        defaults.removeObject(forKey: formerConsentKey)
    }

    private static func postChange() {
        #if !targetEnvironment(macCatalyst)
            FileProviderDarwinNotify.post(name: AppGroup.keyboardSettingsDidChangeNotification)
        #endif
    }

    static func lastKnownHasFullAccess(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> Bool {
        defaults?.bool(forKey: lastKnownFullAccessKey) ?? false
    }

    /// Whether the keyboard has said once that speech recognition would let it hear all languages.
    static func hasShownSpeechHint(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> Bool {
        defaults?.bool(forKey: speechHintShownKey) ?? false
    }

    static func recordSpeechHint(in defaults: UserDefaults? = AppGroup.sharedDefaults) {
        defaults?.set(true, forKey: speechHintShownKey)
    }

    static func lastActiveDate(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> Date? {
        guard let timestamp = defaults?.object(forKey: lastActiveTimestampKey) as? TimeInterval, timestamp > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    static func recordExtensionObservation(
        hasFullAccess: Bool,
        at now: Date = .now,
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
        notify: Bool = true,
    ) {
        guard let defaults else { return }
        let previous = defaults.bool(forKey: lastKnownFullAccessKey)
        defaults.set(hasFullAccess, forKey: lastKnownFullAccessKey)
        defaults.set(now.timeIntervalSince1970, forKey: lastActiveTimestampKey)
        if notify, previous != hasFullAccess {
            #if !targetEnvironment(macCatalyst)
                FileProviderDarwinNotify.post(name: AppGroup.keyboardSettingsDidChangeNotification)
            #endif
        }
    }

    static func reset(in defaults: UserDefaults? = AppGroup.sharedDefaults) {
        guard let defaults else { return }
        for key in allKeys {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Live readiness snapshot inspected by main-app Settings and Setup Guide.
struct KeyboardSetupStatus: Equatable, Sendable {
    let isMicrophoneAuthorized: Bool
    let isKeyboardAdded: Bool
    let hasFullAccess: Bool

    var isReady: Bool {
        isMicrophoneAuthorized && isKeyboardAdded && hasFullAccess
    }

    @MainActor
    static func current(
        standardDefaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = AppGroup.sharedDefaults,
        microphoneAuthorized: Bool? = nil,
    ) -> KeyboardSetupStatus {
        let micGranted: Bool = if let microphoneAuthorized {
            microphoneAuthorized
        } else {
            AVAudioApplication.shared.recordPermission == .granted
        }
        let installedKeyboards = standardDefaults.object(forKey: "AppleKeyboards") as? [String]
        let isAdded: Bool = if let installedKeyboards, !installedKeyboards.isEmpty {
            installedKeyboards.contains {
                $0.caseInsensitiveCompare(KeyboardPreferences.keyboardBundleIdentifier) == .orderedSame
            }
        } else {
            KeyboardPreferences.lastActiveDate(in: sharedDefaults) != nil
        }
        let hasFullAccess = isAdded && KeyboardPreferences.lastKnownHasFullAccess(in: sharedDefaults)
        return KeyboardSetupStatus(
            isMicrophoneAuthorized: micGranted,
            isKeyboardAdded: isAdded,
            hasFullAccess: hasFullAccess,
        )
    }
}
