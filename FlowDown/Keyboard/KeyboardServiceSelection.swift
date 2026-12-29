import Foundation
import Storage

enum KeyboardTranscriptionChoice: Equatable, Sendable {
    case systemVoice
    case account(KeyboardSubscriptionAccount)
    /// The chosen service has no sign-in any more. Another one never takes over silently.
    case signedOut
}

/// A model for Tidy and Translate.
enum KeyboardTextModel: Equatable, Sendable {
    case apple
    case subscription(ManagedModelFile.Model, KeyboardSubscriptionAccount)
    case cloud(CloudModelFile)

    /// The id the model has everywhere in FlowDown. For a subscription as `SubscriptionModelID` makes it.
    var id: String {
        switch self {
        case .apple: KeyboardAppleModel.identifier
        case let .subscription(model, account): "fdmm.\(account.accountID).\(model.identifier)"
        case let .cloud(model): model.objectId
        }
    }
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
              KeyboardPreferences.hasAccepted(account.provider.rawValue, for: .speech, in: defaults)
        else { return .systemVoice }
        return (account.provider == .chatGPT && account.isFormerChatGPTSignIn) ? .signedOut : .account(account)
    }

    /// Nil when nothing was chosen or the chosen model is gone. No other cloud model ever takes its place.
    static func chosenTextModel(
        among accounts: [KeyboardSubscriptionAccount],
        cloudModels: [CloudModelFile],
        in defaults: UserDefaults? = AppGroup.sharedDefaults,
    ) -> KeyboardTextModel? {
        guard let id = KeyboardPreferences.textModelID(in: defaults) else { return nil }
        let subscriptions = accounts.lazy.flatMap { account in
            account.models.lazy.filter(\.isEnabled).map { KeyboardTextModel.subscription($0, account) }
        }
        return subscriptions.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
            ?? cloudModels.first { $0.objectId == id }.map(KeyboardTextModel.cloud)
    }

    /// The chosen model, or else Apple Intelligence where there is one. Reads files and the Keychain and asks the
    /// system, so it stays off the main thread.
    static func textModel() async -> KeyboardTextModel? {
        await Task.detached(priority: .userInitiated) {
            if let chosen = chosenTextModel(among: KeyboardSubscriptionScanner.scanAccounts().accounts, cloudModels: KeyboardSubscriptionScanner.cloudModels()) {
                return chosen
            }
            guard AppGroup.readBool(from: AppGroup.sharedAppleIntelligenceEnabledURL, default: true) else { return nil }
            return KeyboardAppleModel.isAvailable ? .apple : nil
        }.value
    }
}

/// Turns a recording into text with System Voice or a supported subscription, in the keyboard and in FlowDown alike.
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
