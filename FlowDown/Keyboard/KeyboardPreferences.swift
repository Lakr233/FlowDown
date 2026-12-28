import AVFAudio
import Foundation
import Storage
import UIKit

/// Single shared keyboard preference store backed by the App Group `UserDefaults(suiteName: "group.wiki.qaq")`.
/// Stores only the selected subscription account ID (`nil` = System Voice Only), one-time cloud privacy
/// disclosure acknowledgement, and extension-observed Full Access readiness.
enum KeyboardPreferences {
    static let keyboardBundleIdentifier = "wiki.qaq.flow.FlowDownKeyboard"

    static let selectedAccountIDKey = "Keyboard.SelectedSubscriptionAccountID"
    static let cloudDisclosureAcceptedKey = "Keyboard.CloudDisclosureAccepted"
    static let lastKnownFullAccessKey = "Keyboard.LastKnownHasFullAccess"
    static let lastActiveTimestampKey = "Keyboard.LastActiveTimestamp"

    static let allKeys: [String] = [
        selectedAccountIDKey,
        cloudDisclosureAcceptedKey,
        lastKnownFullAccessKey,
        lastActiveTimestampKey,
    ]

    static func selectedAccountID(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> String? {
        guard let raw = defaults?.string(forKey: selectedAccountIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        return raw
    }

    static func setSelectedAccountID(
        _ accountID: String?,
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
        notify: Bool = true,
    ) {
        guard let defaults else { return }
        let cleaned = accountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleaned, !cleaned.isEmpty {
            defaults.set(cleaned, forKey: selectedAccountIDKey)
        } else {
            defaults.removeObject(forKey: selectedAccountIDKey)
        }
        if notify {
            #if !targetEnvironment(macCatalyst)
                FileProviderDarwinNotify.post(name: AppGroup.keyboardSettingsDidChangeNotification)
            #endif
        }
    }

    static func hasAcceptedCloudDisclosure(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> Bool {
        defaults?.bool(forKey: cloudDisclosureAcceptedKey) ?? false
    }

    static func setCloudDisclosureAccepted(
        _ accepted: Bool,
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) {
        defaults?.set(accepted, forKey: cloudDisclosureAcceptedKey)
    }

    static func lastKnownHasFullAccess(in defaults: UserDefaults? = AppGroup.sharedDefaults) -> Bool {
        defaults?.bool(forKey: lastKnownFullAccessKey) ?? false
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
