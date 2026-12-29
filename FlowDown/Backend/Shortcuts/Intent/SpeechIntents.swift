import AppIntents
import Foundation
import os
import Storage
import UniformTypeIdentifiers

extension ShortcutsEntities {
    struct TranscriptionServiceEntity: AppEntity, ShortcutSearchableEntity, Identifiable, Equatable {
        static let systemVoiceID = "system"
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Transcription Service"))
        static let defaultQuery = TranscriptionServiceQuery()

        let id: String
        let displayName: String
        let subtitle: String?

        static var systemVoice: Self {
            Self(id: systemVoiceID, displayName: String(localized: "System Voice"), subtitle: nil)
        }

        init(id: String, displayName: String, subtitle: String? = nil) {
            self.id = id
            self.displayName = displayName
            self.subtitle = subtitle
        }

        init(account: KeyboardSubscriptionAccount) {
            self.init(id: account.accountID, displayName: account.displayName, subtitle: account.menuSubtitle)
        }

        var displayRepresentation: DisplayRepresentation {
            let title = LocalizedStringResource(stringLiteral: displayName)
            if let subtitle = subtitle?.nilIfEmpty {
                return DisplayRepresentation(title: title, subtitle: LocalizedStringResource(stringLiteral: subtitle))
            }
            return DisplayRepresentation(title: title)
        }

        func matches(_ term: String) -> Bool {
            let lower = term.lowercased()
            return displayName.lowercased().contains(lower)
                || (subtitle?.lowercased().contains(lower) ?? false)
                || id.lowercased().contains(lower)
        }
    }

    struct TranscriptionServiceQuery: EntityStringQuery, ShortcutEntityQuery {
        typealias Entity = TranscriptionServiceEntity
        static let findIntentDescription: IntentDescription? = IntentDescription(
            LocalizedStringResource("Choose System Voice or a signed-in transcription subscription in FlowDown."),
            categoryName: LocalizedStringResource("Transcription"),
        )

        static func entities(from accounts: [KeyboardSubscriptionAccount]) -> [TranscriptionServiceEntity] {
            let eligible = ShortcutTranscriptionHandler.eligibleTranscriptionAccounts(from: accounts)
            return [.systemVoice] + eligible.map(TranscriptionServiceEntity.init(account:))
        }

        func entities(for identifiers: [TranscriptionServiceEntity.ID]) async throws -> [TranscriptionServiceEntity] {
            let lowercased = Set(identifiers.map { $0.lowercased() })
            return await loadEntities().filter { lowercased.contains($0.id.lowercased()) }
        }

        func suggestedEntities() async throws -> [TranscriptionServiceEntity] {
            await loadEntities()
        }

        func loadEntities() async -> [TranscriptionServiceEntity] {
            guard AppEnvironment.isBootstrapped, (try? await ShortcutEnvironmentGuard.modelsLoaded()) != nil else {
                return [.systemVoice]
            }
            let accounts = await MainActor.run {
                ShortcutTranscriptionHandler.liveSignedInAccounts()
            }
            return Self.entities(from: accounts)
        }
    }
}

/// Adapts `SubscriptionCredentialStoring` (the main app's Keychain store) to `KeyboardCredentialStoring`
/// so Shortcuts transcription reads and writes the same Keychain items as `SubscriptionSessions` on both
/// iOS (including legacy access-group read/migration fallback) and Mac Catalyst (`accessGroup = nil`).
final class MainAppKeyboardCredentialStore: KeyboardCredentialStoring, @unchecked Sendable {
    private let store: any SubscriptionCredentialStoring

    init(store: any SubscriptionCredentialStoring = SubscriptionCredentialKeychainStore.shared) {
        self.store = store
    }

    func credential(for accountID: String) throws -> KeyboardStoredCredential? {
        do {
            guard let credential = try store.credential(for: accountID) else { return nil }
            let data = try JSONEncoder().encode(credential)
            return try? JSONDecoder().decode(KeyboardStoredCredential.self, from: data)
        } catch let error as SubscriptionError {
            throw Self.mapError(error)
        }
    }

    func save(_ credential: KeyboardStoredCredential, for accountID: String) throws {
        do {
            let data = try JSONEncoder().encode(credential)
            let mainCredential = try JSONDecoder().decode(SubscriptionCredential.self, from: data)
            try store.save(mainCredential, for: accountID)
        } catch let error as SubscriptionError {
            throw Self.mapError(error)
        }
    }

    func hostID() throws -> String? {
        do {
            return try store.hostID()
        } catch let error as SubscriptionError {
            throw Self.mapError(error)
        }
    }

    private static func mapError(_ error: SubscriptionError) -> KeyboardCredentialError {
        switch error {
        case .deviceLocked: .deviceLocked
        default: .keychainUnavailable
        }
    }
}

struct ShortcutTranscriptionHandler: Sendable {
    typealias Transcoder = @Sendable (IntentFile) async throws -> Data
    typealias Transcriber = @Sendable (URL, KeyboardTranscriptionChoice) async -> Result<String, KeyboardServiceFailure>
    typealias AccountsProvider = @Sendable () async -> [KeyboardSubscriptionAccount]
    typealias DefaultSelectionProvider = @Sendable ([KeyboardSubscriptionAccount]) -> KeyboardTranscriptionChoice

    private static let sharedLock = OSAllocatedUnfairLock(initialState: ShortcutTranscriptionHandler())
    private static let defaultTranscriberInstance = makeDefaultTranscriber()

    static var shared: ShortcutTranscriptionHandler {
        get { sharedLock.withLock { $0 } }
        set { sharedLock.withLock { $0 = newValue } }
    }

    let transcode: Transcoder
    let transcriber: Transcriber
    let accountsProvider: AccountsProvider
    let defaultSelectionProvider: DefaultSelectionProvider
    let temporaryDirectory: URL

    init(
        transcode: @escaping Transcoder = ShortcutTranscriptionHandler.defaultTranscode,
        transcribe: @escaping Transcriber = ShortcutTranscriptionHandler.defaultTranscribe,
        accountsProvider: @escaping AccountsProvider = ShortcutTranscriptionHandler.defaultAccountsProvider,
        defaultSelectionProvider: @escaping DefaultSelectionProvider = { KeyboardServiceSelection.transcription(among: $0) },
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
    ) {
        self.transcode = transcode
        transcriber = transcribe
        self.accountsProvider = accountsProvider
        self.defaultSelectionProvider = defaultSelectionProvider
        self.temporaryDirectory = temporaryDirectory
    }

    static func defaultTranscode(_ file: IntentFile) async throws -> Data {
        try await ShortcutFileReader.transcodeAudio(from: file, output: .speechWAV).data
    }

    static func defaultTranscribe(
        _ recording: URL,
        choice: KeyboardTranscriptionChoice,
    ) async -> Result<String, KeyboardServiceFailure> {
        await defaultTranscriberInstance.transcribe(recording, with: choice)
    }

    static func defaultAccountsProvider() async -> [KeyboardSubscriptionAccount] {
        await MainActor.run {
            liveSignedInAccounts()
        }
    }

    static func makeDefaultTranscriber(
        credentialStore: any SubscriptionCredentialStoring = SubscriptionCredentialKeychainStore.shared,
        lockDirectory: URL? = SubscriptionSessions.defaultLockDirectory,
        onStatePersisted: (@Sendable () -> Void)? = nil,
    ) -> KeyboardRecordingTranscriber {
        let notifyPersisted = onStatePersisted ?? {
            #if !targetEnvironment(macCatalyst)
                FileProviderDarwinNotify.post(name: AppGroup.subscriptionStateDidChangeNotification)
            #endif
            SubscriptionSessions.shared.reloadStates()
        }
        let credentialManager = KeyboardCredentialManager(
            store: MainAppKeyboardCredentialStore(store: credentialStore),
            lockDirectory: lockDirectory,
            onStatePersisted: notifyPersisted,
        )
        return KeyboardRecordingTranscriber(
            systemVoice: SystemSpeechFileTranscriber(),
            service: KeyboardTranscriptionService(credentialManager: credentialManager),
        )
    }

    @MainActor
    static func liveSignedInAccounts(
        store: SubscriptionAccountStore = .shared,
        sessions: SubscriptionSessions = .shared,
    ) -> [KeyboardSubscriptionAccount] {
        let signedIn: [(ManagedModelFile, KeyboardSubscriptionProvider)] = store.accounts.value.compactMap { file in
            guard let provider = KeyboardSubscriptionProvider(rawValue: file.provider),
                  sessions.state(for: file.objectId) == .signedIn
            else { return nil }
            return (file, provider)
        }
        return KeyboardSubscriptionScanner.accounts(for: signedIn, isFormerChatGPTSignIn: sessions.isFormerChatGPTSignIn)
    }

    static func eligibleTranscriptionAccounts(from accounts: [KeyboardSubscriptionAccount]) -> [KeyboardSubscriptionAccount] {
        accounts.filter(\.canTranscribe)
    }

    func resolveChoice(
        service: ShortcutsEntities.TranscriptionServiceEntity?,
        accounts: [KeyboardSubscriptionAccount],
    ) throws -> KeyboardTranscriptionChoice {
        guard let service else {
            switch defaultSelectionProvider(accounts) {
            case .systemVoice:
                return .systemVoice
            case let .account(account):
                guard account.canTranscribe else {
                    throw ShortcutError.transcriptionFailed(
                        String(localized: "The selected transcription account needs to be signed in again in FlowDown."),
                    )
                }
                return .account(account)
            case .signedOut:
                throw ShortcutError.transcriptionFailed(
                    String(localized: "The selected transcription account needs to be signed in again in FlowDown."),
                )
            }
        }

        if service.id.caseInsensitiveCompare(ShortcutsEntities.TranscriptionServiceEntity.systemVoiceID) == .orderedSame {
            return .systemVoice
        }

        let eligible = Self.eligibleTranscriptionAccounts(from: accounts)
        guard let account = eligible.first(where: { $0.accountID.caseInsensitiveCompare(service.id) == .orderedSame }) else {
            throw ShortcutError.transcriptionFailed(
                String(localized: "The selected transcription service is not signed in or unavailable."),
            )
        }
        return .account(account)
    }

    func transcribe(audio: IntentFile, service: ShortcutsEntities.TranscriptionServiceEntity?) async throws -> String {
        let accounts = await accountsProvider()
        let choice = try resolveChoice(service: service, accounts: accounts)

        let wavData = try await transcode(audio)
        guard !wavData.isEmpty else { throw ShortcutError.invalidAudio }

        do {
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            throw ShortcutError.invalidAudio
        }
        let wavURL = temporaryDirectory
            .appendingPathComponent("flowdown-shortcut-stt-\(UUID().uuidString)")
            .appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        do {
            try wavData.write(to: wavURL, options: .atomic)
        } catch {
            throw ShortcutError.invalidAudio
        }

        let result = await transcriber(wavURL, choice)
        switch result {
        case let .success(text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ShortcutError.transcriptionFailed(Self.errorMessage(for: .nothingHeard, choice: choice))
            }
            return trimmed
        case let .failure(failure):
            throw ShortcutError.transcriptionFailed(Self.errorMessage(for: failure, choice: choice))
        }
    }

    static func errorMessage(for failure: KeyboardServiceFailure, choice: KeyboardTranscriptionChoice) -> String {
        let provider: SubscriptionProvider? = if case let .account(account) = choice {
            SubscriptionProvider(rawValue: account.provider.rawValue)
        } else {
            nil
        }
        switch failure {
        case .nothingHeard:
            return String(localized: "No speech detected.")
        case .speechNotAllowed:
            return String(localized: "Speech recognizer is not authorized.")
        case .signInExpired:
            return provider.map { SubscriptionError.signInExpired($0).localizedDescription }
                ?? String(localized: "Sign in again to continue.")
        case .usageLimit:
            return provider.map { SubscriptionError.usageLimitReached($0).localizedDescription }
                ?? String(localized: "Usage limit reached")
        case .refused:
            return String(localized: "The transcription service refused the request.")
        case .offline:
            return String(localized: "No network connection.")
        case .timedOut:
            return String(localized: "Transcription timed out.")
        case .failed:
            return String(localized: "Transcription failed.")
        }
    }
}

@available(iOS 18.0, macCatalyst 18.0, *)
struct SpeechToTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Speech to Text"
    static let description = IntentDescription(
        LocalizedStringResource("Transcribe an audio file into text using System Voice or a signed-in transcription subscription."),
        categoryName: LocalizedStringResource("Transcription"),
    )

    @Parameter(title: "Audio", supportedContentTypes: [.audio], requestValueDialog: "Select an audio file to transcribe.")
    var audio: IntentFile

    @Parameter(
        title: "Service",
        description: "Optional transcription service. Defaults to the Keyboard Speech to Text setting, or System Voice.",
        default: nil,
    )
    var service: ShortcutsEntities.TranscriptionServiceEntity?

    static var parameterSummary: some ParameterSummary {
        When(\.$service, .hasAnyValue) {
            Summary("Transcribe \(\.$audio) using \(\.$service)") {
                \.$audio
                \.$service
            }
        } otherwise: {
            Summary("Transcribe \(\.$audio)") {
                \.$audio
                \.$service
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await ShortcutEnvironmentGuard.modelsLoaded()
        let text = try await ShortcutTranscriptionHandler.shared.transcribe(audio: audio, service: service)
        return .result(value: text, dialog: .verbatim(text))
    }
}
