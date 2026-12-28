import Foundation

enum KeyboardTranscriptionChoice: Equatable, Sendable {
    case systemVoice
    case account(KeyboardSubscriptionAccount)
    /// The chosen service has no sign-in any more. Another one never takes over silently.
    case signedOut
}

/// Who transcribes and who handles Tidy and Translate, as chosen in Settings > Extensions > Keyboard.
enum KeyboardServiceSelection {
    static func transcription(
        among accounts: [KeyboardSubscriptionAccount],
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) -> KeyboardTranscriptionChoice {
        guard let id = KeyboardPreferences.transcriptionAccountID(in: defaults) else { return .systemVoice }
        guard let account = accounts.first(where: { $0.accountID.caseInsensitiveCompare(id) == .orderedSame }) else { return .signedOut }
        guard account.provider.canTranscribe,
              KeyboardPreferences.hasAccepted(account.provider, for: .speech, in: defaults)
        else { return .systemVoice }
        return account.isFormerChatGPTSignIn ? .signedOut : .account(account)
    }

    /// The chosen account whether or not the person agreed to send text to it.
    static func chosenTextActionAccount(
        among accounts: [KeyboardSubscriptionAccount],
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) -> KeyboardSubscriptionAccount? {
        switch KeyboardPreferences.textActionAccount(in: defaults) {
        case .automatic: accounts.first
        case .none: nil
        case let .account(id): accounts.first { $0.accountID.caseInsensitiveCompare(id) == .orderedSame }
        }
    }

    static func textActionAccount(
        among accounts: [KeyboardSubscriptionAccount],
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) -> KeyboardSubscriptionAccount? {
        chosenTextActionAccount(among: accounts, in: defaults).flatMap {
            KeyboardPreferences.hasAccepted($0.provider, for: .text, in: defaults) ? $0 : nil
        }
    }
}

/// Turns a recording into text with the chosen service, in the keyboard and in FlowDown alike.
struct KeyboardRecordingTranscriber: Sendable {
    var systemVoice: any KeyboardSystemTranscribing = SystemSpeechFileTranscriber()
    var service: any KeyboardTranscribing = KeyboardTranscriptionService()

    @MainActor
    func transcribe(_ recording: URL, with choice: KeyboardTranscriptionChoice) async -> Result<String, KeyboardServiceFailure> {
        switch choice {
        case .systemVoice: await systemVoice.transcribe(recording, in: SystemSpeechLanguages.candidates)
        case let .account(account): await service.transcribe(recording, using: account)
        case .signedOut: .failure(.signInExpired)
        }
    }

    @MainActor
    func leavesOutLanguage() async -> Bool { await systemVoice.leavesOutLanguage(of: SystemSpeechLanguages.candidates) }
}

/// The eight languages of FlowDown, as targets of Translate. Follows the system languages.
enum KeyboardTranslationLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case korean = "ko"
    case german = "de"
    case french = "fr"
    case spanish = "es"

    init?(systemLanguage identifier: String) {
        let language = Locale.Language(identifier: identifier)
        guard let code = language.languageCode?.identifier else { return nil }
        if code == "zh" {
            self = language.maximalIdentifier.contains("Hant") ? .traditionalChinese : .simplifiedChinese
        } else if let match = Self(rawValue: code) {
            self = match
        } else {
            return nil
        }
    }

    var promptName: String { Self.promptName(for: rawValue) }

    static func promptName(for identifier: String) -> String {
        Locale(identifier: "en").localizedString(forIdentifier: identifier) ?? identifier
    }

    /// English, or for people who already use the system in English, their second language.
    static func `default`(preferredLanguages: [String] = Locale.preferredLanguages) -> Self {
        guard preferredLanguages.first.flatMap(Self.init(systemLanguage:)) == .english else { return .english }
        return preferredLanguages.dropFirst().lazy
            .compactMap(Self.init(systemLanguage:))
            .first { $0 != .english } ?? .spanish
    }
}
