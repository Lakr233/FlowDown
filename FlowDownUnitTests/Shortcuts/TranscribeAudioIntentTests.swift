import AppIntents
import AVFoundation
@testable import FlowDown
import Foundation
import os
import Storage
import Testing
import UniformTypeIdentifiers

@Suite(.serialized, .globalAppState)
struct TranscribeAudioIntentTests {
    private static func makeAccount(
        id: String,
        provider: KeyboardSubscriptionProvider,
        displayName: String? = nil,
        accountLabel: String = "user@example.com",
        isFormerChatGPTSignIn: Bool = false,
    ) -> KeyboardSubscriptionAccount {
        KeyboardSubscriptionAccount(
            accountID: id,
            provider: provider,
            displayName: displayName ?? provider.title,
            accountLabel: accountLabel,
            region: nil,
            models: [],
            isFormerChatGPTSignIn: isFormerChatGPTSignIn,
        )
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    // MARK: - AudioTranscoder.OutputFormat.speechWAV

    @Test
    func `AudioTranscoder speechWAV properties and real 16kHz mono WAV transcoding`() async throws {
        let format = AudioTranscoder.OutputFormat.speechWAV
        #expect(format.fileType == .wav)
        #expect(format.fileExtension == "wav")
        #expect(format.targetSampleRate == 16000.0)
        #expect(format.targetChannelCount(from: 2) == 1)
        #expect(format.targetChannelCount(from: 1) == 1)
        #expect(format.targetChannelCount(from: 0) == 1)

        let stereo44k = STTest.wavData(sampleRate: 44100, channelCount: 2, duration: 0.15)
        let result = try await AudioTranscoder.transcode(data: stereo44k, fileExtension: "wav", output: .speechWAV)
        #expect(result.format == "wav")
        #expect(result.duration > 0)
        #expect(result.data.count > 44)
        #expect(result.data.starts(with: Data("RIFF".utf8)))
        #expect(Data(result.data[8 ..< 12]) == Data("WAVE".utf8))
        #expect(Self.readUInt16LE(result.data, offset: 20) == 1) // PCM
        #expect(Self.readUInt16LE(result.data, offset: 22) == 1) // mono
        #expect(Self.readUInt32LE(result.data, offset: 24) == 16000) // 16 kHz
        #expect(Self.readUInt16LE(result.data, offset: 34) == 16) // 16-bit
    }

    // MARK: - Entity & Query

    @Test
    func `TranscriptionServiceEntity matches displayName, subtitle, and id case-insensitively`() {
        let system = ShortcutsEntities.TranscriptionServiceEntity.systemVoice
        #expect(system.id == ShortcutsEntities.TranscriptionServiceEntity.systemVoiceID)
        #expect(system.subtitle == nil)
        #expect(system.matches("system"))
        #expect(system.matches(system.displayName.uppercased()))
        #expect(!system.matches("openrouter"))

        let singleAccount = Self.makeAccount(id: "ACCT-OR-1", provider: .openRouter, accountLabel: "voice@example.com")
        let singleEntity = ShortcutsEntities.TranscriptionServiceEntity(account: singleAccount)
        #expect(singleEntity.id == "ACCT-OR-1")
        #expect(singleEntity.displayName == "OpenRouter")
        #expect(singleEntity.subtitle == "voice@example.com")
        #expect(singleEntity.matches("openrouter"))
        #expect(singleEntity.matches("VOICE@EXAMPLE.COM"))
        #expect(singleEntity.matches("acct-or-1"))
        #expect(!singleEntity.matches("gemini"))

        // Multi-account disambiguated displayName omits redundant subtitle.
        let disambiguated = Self.makeAccount(
            id: "acct-gpt-2",
            provider: .chatGPT,
            displayName: "ChatGPT (work@example.com)",
            accountLabel: "work@example.com",
        )
        let disambiguatedEntity = ShortcutsEntities.TranscriptionServiceEntity(account: disambiguated)
        #expect(disambiguatedEntity.subtitle == nil)
        #expect(disambiguatedEntity.matches("work@example.com"))
    }

    @Test
    func `TranscriptionServiceQuery entities include System Voice and eligible transcribing accounts only`() {
        let accounts = [
            Self.makeAccount(id: "acct-chatgpt", provider: .chatGPT),
            Self.makeAccount(id: "acct-chatgpt-former", provider: .chatGPT, isFormerChatGPTSignIn: true),
            Self.makeAccount(id: "acct-google", provider: .googleAIUltra),
            Self.makeAccount(id: "acct-openrouter", provider: .openRouter),
            Self.makeAccount(id: "acct-opencode-zen", provider: .openCodeZen),
            Self.makeAccount(id: "acct-claude", provider: .claude),
            Self.makeAccount(id: "acct-kimi", provider: .kimiCode),
            Self.makeAccount(id: "acct-xai", provider: .xai),
        ]
        let entities = ShortcutsEntities.TranscriptionServiceQuery.entities(from: accounts)
        #expect(entities.map(\.id) == [
            ShortcutsEntities.TranscriptionServiceEntity.systemVoiceID,
            "acct-chatgpt",
            "acct-google",
            "acct-openrouter",
            "acct-opencode-zen",
        ])
    }

    // MARK: - Selection Resolution

    @Test
    func `Handler default selection uses System Voice, configured subscription, or throws when signed out`() throws {
        let suite = "fd-shortcut-stt-selection-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let google = Self.makeAccount(id: "acct-google", provider: .googleAIUltra)
        let openRouter = Self.makeAccount(id: "acct-openrouter", provider: .openRouter)
        let handler = ShortcutTranscriptionHandler(
            defaultSelectionProvider: { KeyboardServiceSelection.transcription(among: $0, in: UserDefaults(suiteName: suite)) },
        )

        // Default with no keyboard setting -> System Voice.
        #expect(try handler.resolveChoice(service: nil, accounts: [google, openRouter]) == .systemVoice)

        // Configured & accepted subscription -> uses that account.
        KeyboardPreferences.setTranscriptionAccountID(google.accountID, in: defaults)
        KeyboardPreferences.accept(KeyboardSubscriptionProvider.googleAIUltra.rawValue, for: .speech, in: defaults)
        #expect(try handler.resolveChoice(service: nil, accounts: [google, openRouter]) == .account(google))

        // Configured subscription missing (signed out) -> throws clear ShortcutError.transcriptionFailed.
        do {
            _ = try handler.resolveChoice(service: nil, accounts: [openRouter])
            Issue.record("Expected ShortcutError.transcriptionFailed when default account is signed out")
        } catch let error as ShortcutError {
            guard case let .transcriptionFailed(message) = error else {
                Issue.record("Expected transcriptionFailed, got \(error)")
                return
            }
            #expect(!message.isEmpty)
        }

        // Default selection pointing to a former ChatGPT sign-in -> throws ShortcutError.transcriptionFailed.
        let formerChatGPT = Self.makeAccount(id: "acct-former", provider: .chatGPT, isFormerChatGPTSignIn: true)
        let formerHandler = ShortcutTranscriptionHandler(defaultSelectionProvider: { _ in .account(formerChatGPT) })
        do {
            _ = try formerHandler.resolveChoice(service: nil, accounts: [formerChatGPT])
            Issue.record("Expected ShortcutError.transcriptionFailed for former ChatGPT sign-in")
        } catch let error as ShortcutError {
            guard case .transcriptionFailed = error else {
                Issue.record("Expected transcriptionFailed, got \(error)")
                return
            }
        }
    }

    @Test
    func `Handler explicit service selects System Voice or any of the four subscription providers`() throws {
        let chatGPT = Self.makeAccount(id: "acct-chatgpt", provider: .chatGPT)
        let google = Self.makeAccount(id: "acct-google", provider: .googleAIUltra)
        let openRouter = Self.makeAccount(id: "acct-openrouter", provider: .openRouter)
        let openCodeZen = Self.makeAccount(id: "acct-opencode-zen", provider: .openCodeZen)
        let accounts = [chatGPT, google, openRouter, openCodeZen]
        let handler = ShortcutTranscriptionHandler()

        #expect(try handler.resolveChoice(service: .systemVoice, accounts: accounts) == .systemVoice)
        let upperSystem = ShortcutsEntities.TranscriptionServiceEntity(id: "SYSTEM", displayName: "System Voice")
        #expect(try handler.resolveChoice(service: upperSystem, accounts: accounts) == .systemVoice)

        for account in accounts {
            let entity = ShortcutsEntities.TranscriptionServiceEntity(
                id: account.accountID.uppercased(),
                displayName: account.displayName,
            )
            #expect(try handler.resolveChoice(service: entity, accounts: accounts) == .account(account))
        }
    }

    @Test
    func `Handler rejects missing, signed-out, former ChatGPT, and non-transcribing explicit services`() async throws {
        let claude = Self.makeAccount(id: "acct-claude", provider: .claude)
        let formerChatGPT = Self.makeAccount(id: "acct-former", provider: .chatGPT, isFormerChatGPTSignIn: true)
        let transcoderCalled = OSAllocatedUnfairLock(initialState: false)
        let handler = ShortcutTranscriptionHandler(
            transcode: { _ in
                transcoderCalled.withLock { $0 = true }
                return STTest.wavData()
            },
            transcribe: { _, _ in .success("should not run") },
            accountsProvider: { [claude, formerChatGPT] },
        )
        let audio = IntentFile(data: STTest.wavData(), filename: "clip.wav", type: .wav)

        for invalidID in ["acct-missing", claude.accountID, formerChatGPT.accountID] {
            let service = ShortcutsEntities.TranscriptionServiceEntity(id: invalidID, displayName: "Invalid")
            do {
                _ = try await handler.transcribe(audio: audio, service: service)
                Issue.record("Expected ShortcutError.transcriptionFailed for \(invalidID)")
            } catch let error as ShortcutError {
                guard case let .transcriptionFailed(message) = error else {
                    Issue.record("Expected transcriptionFailed for \(invalidID), got \(error)")
                    return
                }
                #expect(!message.isEmpty)
            }
        }
        #expect(!transcoderCalled.withLock { $0 })
    }

    // MARK: - Transcoding & Temp File Cleanup

    @Test
    func `Handler transcodes audio to 16kHz mono WAV and cleans up temp file on success and failure`() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-shortcut-stt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let openRouter = Self.makeAccount(id: "acct-openrouter", provider: .openRouter)
        let observed = OSAllocatedUnfairLock<(url: URL?, data: Data?, choice: KeyboardTranscriptionChoice?)>(initialState: (nil, nil, nil))

        let successHandler = ShortcutTranscriptionHandler(
            transcode: ShortcutTranscriptionHandler.defaultTranscode,
            transcribe: { url, choice in
                let data = try? Data(contentsOf: url)
                observed.withLock { $0 = (url, data, choice) }
                return .success("  Hello from Shortcut. \n")
            },
            accountsProvider: { [openRouter] },
            temporaryDirectory: tempDir,
        )

        let stereoInput = IntentFile(
            data: STTest.wavData(sampleRate: 44100, channelCount: 2, duration: 0.12),
            filename: "voice-memo.wav",
            type: .wav,
        )
        let text = try await successHandler.transcribe(
            audio: stereoInput,
            service: ShortcutsEntities.TranscriptionServiceEntity(account: openRouter),
        )
        #expect(text == "Hello from Shortcut.")

        let snapshot = observed.withLock { $0 }
        let wavURL = try #require(snapshot.url)
        let wavData = try #require(snapshot.data)
        #expect(snapshot.choice == .account(openRouter))
        #expect(wavURL.pathExtension == "wav")
        #expect(wavData.starts(with: Data("RIFF".utf8)))
        #expect(Self.readUInt16LE(wavData, offset: 22) == 1)
        #expect(Self.readUInt32LE(wavData, offset: 24) == 16000)
        #expect(!FileManager.default.fileExists(atPath: wavURL.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).isEmpty)

        // Failure case still cleans up the temp WAV file.
        let failureURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let failingHandler = ShortcutTranscriptionHandler(
            transcode: { _ in STTest.wavData() },
            transcribe: { url, _ in
                #expect(FileManager.default.fileExists(atPath: url.path))
                failureURL.withLock { $0 = url }
                return .failure(.offline)
            },
            accountsProvider: { [] },
            defaultSelectionProvider: { _ in .systemVoice },
            temporaryDirectory: tempDir,
        )
        do {
            _ = try await failingHandler.transcribe(audio: stereoInput, service: nil)
            Issue.record("Expected ShortcutError.transcriptionFailed on .offline")
        } catch let error as ShortcutError {
            guard case let .transcriptionFailed(message) = error else {
                Issue.record("Expected transcriptionFailed, got \(error)")
                return
            }
            #expect(message == ShortcutTranscriptionHandler.errorMessage(for: .offline, choice: .systemVoice))
        }
        let cleanedFailureURL = try #require(failureURL.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: cleanedFailureURL.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).isEmpty)

        // Whitespace-only transcript maps to .nothingHeard and cleans up temp WAV file.
        let blankHandler = ShortcutTranscriptionHandler(
            transcode: { _ in STTest.wavData() },
            transcribe: { _, _ in .success("  \n\t ") },
            accountsProvider: { [] },
            defaultSelectionProvider: { _ in .systemVoice },
            temporaryDirectory: tempDir,
        )
        do {
            _ = try await blankHandler.transcribe(audio: stereoInput, service: nil)
            Issue.record("Expected ShortcutError.transcriptionFailed on blank transcript")
        } catch let error as ShortcutError {
            guard case let .transcriptionFailed(message) = error else {
                Issue.record("Expected transcriptionFailed, got \(error)")
                return
            }
            #expect(message == ShortcutTranscriptionHandler.errorMessage(for: .nothingHeard, choice: .systemVoice))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).isEmpty)

        // Empty transcoded audio throws ShortcutError.invalidAudio.
        let emptyHandler = ShortcutTranscriptionHandler(
            transcode: { _ in Data() },
            transcribe: { _, _ in .success("unreachable") },
            accountsProvider: { [] },
            defaultSelectionProvider: { _ in .systemVoice },
            temporaryDirectory: tempDir,
        )
        do {
            _ = try await emptyHandler.transcribe(audio: stereoInput, service: nil)
            Issue.record("Expected ShortcutError.invalidAudio for empty audio")
        } catch let error as ShortcutError {
            guard case .invalidAudio = error else {
                Issue.record("Expected invalidAudio, got \(error)")
                return
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).isEmpty)
    }

    // MARK: - Error Mapping & Credential Store Bridge

    @Test
    func `Error mapping covers all KeyboardServiceFailure cases and ShortcutError.transcriptionFailed`() {
        let openRouter = Self.makeAccount(id: "acct-openrouter", provider: .openRouter)
        let allFailures: [KeyboardServiceFailure] = [
            .nothingHeard, .speechNotAllowed, .signInExpired, .usageLimit,
            .refused, .offline, .timedOut, .failed,
        ]
        for failure in allFailures {
            let systemMsg = ShortcutTranscriptionHandler.errorMessage(for: failure, choice: .systemVoice)
            let accountMsg = ShortcutTranscriptionHandler.errorMessage(for: failure, choice: .account(openRouter))
            #expect(!systemMsg.isEmpty, "systemVoice message for \(failure)")
            #expect(!accountMsg.isEmpty, "account message for \(failure)")
        }

        #expect(
            ShortcutTranscriptionHandler.errorMessage(for: .signInExpired, choice: .account(openRouter))
                == SubscriptionError.signInExpired(.openRouter).localizedDescription,
        )
        #expect(
            ShortcutTranscriptionHandler.errorMessage(for: .usageLimit, choice: .account(openRouter))
                == SubscriptionError.usageLimitReached(.openRouter).localizedDescription,
        )
        #expect(ShortcutError.transcriptionFailed("Custom STT failure").errorDescription == "Custom STT failure")
    }

    @Test
    func `MainAppKeyboardCredentialStore bridges credentials, hostID, and maps Keychain errors`() throws {
        let memory = SubscriptionCredentialMemoryStore()
        try memory.saveHostID("host-123")
        let adapter = MainAppKeyboardCredentialStore(store: memory)

        #expect(try adapter.hostID() == "host-123")
        #expect(try adapter.credential(for: "acct-1") == nil)

        let saved = KeyboardStoredCredential(
            tokens: .init(access: "acc-1", refresh: "ref-1", expiresAt: Date(timeIntervalSince1970: 2_000_000_000), earliestRefreshAt: nil, scopes: ["read"]),
            idToken: nil,
            clientID: "client-1",
            subject: "sub-1",
            savedAt: Date(timeIntervalSince1970: 1_700_000_000),
            provider: "openrouter",
            kwwkCredentials: nil,
            kwwkStoreID: "openrouter",
        )
        try adapter.save(saved, for: "ACCT-1")
        let reloaded = try #require(try adapter.credential(for: "acct-1"))
        #expect(reloaded.tokens?.access == "acc-1")
        #expect(reloaded.provider == "openrouter")
        #expect(reloaded.kwwkStoreID == "openrouter")

        memory.readError = .deviceLocked
        #expect(throws: KeyboardCredentialError.deviceLocked) {
            _ = try adapter.credential(for: "acct-1")
        }
        memory.readError = .keychainUnavailable
        #expect(throws: KeyboardCredentialError.keychainUnavailable) {
            _ = try adapter.hostID()
        }
    }

    // MARK: - SpeechToTextIntent

    @Test
    @MainActor
    func `SpeechToTextIntent performs transcription through ShortcutTranscriptionHandler.shared`() async throws {
        guard #available(iOS 18.0, macCatalyst 18.0, *) else { return }
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let original = ShortcutTranscriptionHandler.shared
        defer { ShortcutTranscriptionHandler.shared = original }

        let openCodeZen = Self.makeAccount(id: "acct-zen", provider: .openCodeZen)
        let pickedChoice = OSAllocatedUnfairLock<KeyboardTranscriptionChoice?>(initialState: nil)
        ShortcutTranscriptionHandler.shared = ShortcutTranscriptionHandler(
            transcode: { _ in STTest.wavData() },
            transcribe: { _, choice in
                pickedChoice.withLock { $0 = choice }
                return .success("Transcribed via intent.")
            },
            accountsProvider: { [openCodeZen] },
        )

        let intent = STTest.make(SpeechToTextIntent()) {
            $0.audio = IntentFile(data: STTest.wavData(), filename: "note.wav", type: .wav)
            $0.service = ShortcutsEntities.TranscriptionServiceEntity(account: openCodeZen)
        }
        let result = try await intent.perform()
        #expect(result.value == "Transcribed via intent.")
        #expect(pickedChoice.withLock { $0 } == .account(openCodeZen))
    }
}
