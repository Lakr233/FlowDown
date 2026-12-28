import AVFAudio
import CryptoKit
@testable import FlowDown
import Foundation
import KWWKAI
import os
import Security
import Speech
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct FlowDownKeyboardTests {
    // MARK: - Recording, watchdog and memory

    @Test
    func `watchdog policy enforces 3s dead-man stop, 1.5s wall-clock jump, and 3s vs 8s Bluetooth handshake timeout`() {
        #expect(AudioCaptureWatchdogPolicy.handshakeTimeout(isBluetoothRoute: false) == 3.0)
        #expect(AudioCaptureWatchdogPolicy.handshakeTimeout(isBluetoothRoute: true) == 8.0)

        #expect(!AudioCaptureWatchdogPolicy.shouldTriggerDeadManStop(lastHeartbeatMs: 10_000, nowMs: 12_999))
        #expect(!AudioCaptureWatchdogPolicy.shouldTriggerDeadManStop(lastHeartbeatMs: 10_000, nowMs: 13_000))
        #expect(AudioCaptureWatchdogPolicy.shouldTriggerDeadManStop(lastHeartbeatMs: 10_000, nowMs: 13_001))

        #expect(!AudioCaptureWatchdogPolicy.detectedWallClockJump(expectedDelta: 1.0, actualWallDelta: 2.4))
        #expect(AudioCaptureWatchdogPolicy.detectedWallClockJump(expectedDelta: 1.0, actualWallDelta: 2.6))
        #expect(AudioCaptureWatchdogPolicy.detectedWallClockJump(expectedDelta: 1.0, actualWallDelta: -1.0))
    }

    @Test
    func `WAV recorder patches RIFF header incrementally and recovery store loads, expires, and clears what is pending`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-wav-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeyboardRecoveryStore(directoryURL: dir)
        let wavURL = try #require(store.recordingURL)
        let recorder = try KeyboardWAVRecorder(fileURL: wavURL, patchIntervalSeconds: 0.0)

        // Append two 1600-byte (50 ms at 16 kHz Int16) chunks and verify header patched before finish().
        var loudSamples = Data(capacity: 1600)
        for i in 0 ..< 800 {
            var sample = Int16(i.isMultiple(of: 2) ? 12_000 : -12_000).littleEndian
            withUnsafeBytes(of: &sample) { loudSamples.append(contentsOf: $0) }
        }
        let silentSamples = Data(count: 1600)

        #expect(KeyboardWAVRecorder.normalizedLevel(forPCM16: silentSamples) == 0)
        #expect(KeyboardWAVRecorder.normalizedLevel(forPCM16: loudSamples) > 0.5)

        recorder.appendPCM16(loudSamples)
        let midDiskData = try Data(contentsOf: wavURL)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: midDiskData) == 1600)

        recorder.appendPCM16(silentSamples)
        recorder.finish()
        let finalDiskData = try Data(contentsOf: wavURL)
        #expect(finalDiskData.count == KeyboardWAVRecorder.headerByteCount + 3200)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: finalDiskData) == 3200)
        #expect(abs(recorder.recordedDurationSeconds - 0.1) < 0.001)

        // A tenth of a second is a touch by accident. It is not offered again.
        #expect(store.loadPending() == nil)
        #expect(!FileManager.default.fileExists(atPath: wavURL.path))

        try Data(count: KeyboardWAVRecorder.headerByteCount + KeyboardWAVRecorder.minPCMByteCount).write(to: wavURL)
        #expect(store.loadPending() == .recording(wavURL))

        // Text from FlowDown comes first while it is fresh and expires after 30 minutes. A recording stays for a day.
        let now = Date()
        store.saveTranscript("Recorded in main app", now: now)
        #expect(store.loadPending(now: now.addingTimeInterval(60)) == .transcript("Recorded in main app"))
        #expect(store.loadPending(now: now.addingTimeInterval(31 * 60)) == .recording(wavURL))
        #expect(store.loadPending(now: now.addingTimeInterval(25 * 3600)) == nil)
        #expect(!FileManager.default.fileExists(atPath: wavURL.path))

        store.saveTranscript("Will be cleared")
        store.clear()
        #expect(store.loadPending() == nil)
    }

    @Test
    func `memory gate enforces 32 MB cold and 24 MB warm thresholds`() {
        let coldLow = KeyboardMemoryGate { 31 * 1024 * 1024 }
        #expect(coldLow.check(webViewLoaded: false) == .insufficientMemory(
            availableBytes: 31 * 1024 * 1024,
            requiredBytes: 32 * 1024 * 1024,
        ))
        #expect(coldLow.check(webViewLoaded: true).isAllowed)

        let warmLow = KeyboardMemoryGate { 20 * 1024 * 1024 }
        #expect(!warmLow.check(webViewLoaded: true).isAllowed)

        let ample = KeyboardMemoryGate { 64 * 1024 * 1024 }
        #expect(ample.check(webViewLoaded: false).isAllowed)
        #expect(ample.check(webViewLoaded: true).isAllowed)
    }

    // MARK: - Credentials, accounts and models

    @Test
    func `KeyboardStoredCredential round-trips main-app SubscriptionCredential JSON without linking KWWKAI`() throws {
        let kwwk = OAuthCredentials(
            access: "access-xyz",
            refresh: "refresh-abc",
            expires: Int64(Date(timeIntervalSince1970: 1_800_000_000).timeIntervalSince1970 * 1000),
            extras: [
                "endpoint": .string("https://api.individual.githubcopilot.com"),
                "project": .string("proj-42"),
                "nested": .object(["count": .int(3), "ok": .bool(true)]),
            ],
        )
        let mainCredential = SubscriptionCredential(
            kwwk: kwwk,
            provider: .googleAIUltra,
            storeID: "google-ai-ultra",
            subject: "subject-123",
        )
        let encodedFromMain = try JSONEncoder().encode(mainCredential)
        let decodedInKeyboard = try JSONDecoder().decode(KeyboardStoredCredential.self, from: encodedFromMain)

        #expect(decodedInKeyboard.resolvedProvider == .googleAIUltra)
        #expect(decodedInKeyboard.tokens?.access == "access-xyz")
        #expect(decodedInKeyboard.tokens?.refresh == "refresh-abc")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["endpoint"]?.stringValue == "https://api.individual.githubcopilot.com")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["project"]?.stringValue == "proj-42")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["nested"]?.objectValue?["count"]?.intValue == 3)

        // Re-encode from keyboard after renewal and decode back into main-app SubscriptionCredential.
        let renewedKeyboard = decodedInKeyboard.renewed(with: KeyboardOAuthCredentials(
            access: "rotated-access",
            refresh: "rotated-refresh",
            expires: Int64(Date(timeIntervalSince1970: 1_800_003_600).timeIntervalSince1970 * 1000),
            extras: decodedInKeyboard.kwwkCredentials?.extras ?? [:],
        ))
        let encodedFromKeyboard = try JSONEncoder().encode(renewedKeyboard)
        let decodedBackInMain = try JSONDecoder().decode(SubscriptionCredential.self, from: encodedFromKeyboard)
        #expect(decodedBackInMain.tokens?.access == "rotated-access")
        #expect(decodedBackInMain.tokens?.refresh == "rotated-refresh")
        #expect(decodedBackInMain.kwwkCredentials?.extras["project"] == .string("proj-42"))
    }

    @Test
    func `subscription scanner includes exactly the 14 lightweight HTTP providers and excludes Cursor, Devin, Kiro, Qoder, unsigned, expired, and locked accounts`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeyboardMemoryCredentialStore()
        var creationSeconds: TimeInterval = 1_700_000_000

        func writeAccount(
            id: String,
            provider: String,
            email: String = "",
            region: String? = nil,
            saveSignedIn: Bool,
            expired: Bool = false,
        ) throws {
            creationSeconds += 1
            let file = makeSampleManagedModelFile(
                objectId: id,
                provider: provider,
                email: email,
                region: region,
                creation: Date(timeIntervalSince1970: creationSeconds),
            )
            let data = try file.encode()
            try data.write(to: dir.appendingPathComponent("\(id).\(SmallFileKind.managedModel.fileExtension)"))
            if saveSignedIn {
                try store.save(makeSampleStoredCredential(provider: provider, includeTokens: !expired), for: id)
            }
        }

        // All 14 allowed providers (signed in)
        for provider in KeyboardSubscriptionProvider.allCases {
            try writeAccount(id: "ok-\(provider.rawValue)", provider: provider.rawValue, email: "\(provider.rawValue)@example.com", saveSignedIn: true)
        }
        // Excluded heavy agent providers (even though signed in!)
        for excluded in ["cursor", "devin", "kiro", "qoder"] {
            try writeAccount(id: "excluded-\(excluded)", provider: excluded, email: "\(excluded)@example.com", saveSignedIn: true)
        }
        // Unsigned and expired accounts on allowed providers
        try writeAccount(id: "unsigned-claude", provider: "anthropic", email: "unsigned@example.com", saveSignedIn: false)
        try writeAccount(id: "expired-chatgpt", provider: "chatgpt", email: "expired@example.com", saveSignedIn: true, expired: true)

        let scan = KeyboardSubscriptionScanner.scanAccounts(directory: dir, credentialStore: store)
        #expect(!scan.hasLockedCredentials)
        #expect(scan.accounts.count == 14)
        #expect(Set(scan.accounts.map(\.provider)) == Set(KeyboardSubscriptionProvider.allCases))
        #expect(!scan.accounts.contains { $0.accountID.hasPrefix("excluded-") })
        #expect(!scan.accounts.contains { $0.accountID == "unsigned-claude" || $0.accountID == "expired-chatgpt" })

        // Verify locked Keychain reports hasLockedCredentials cleanly without throwing.
        store.setReadError(.deviceLocked)
        let lockedScan = KeyboardSubscriptionScanner.scanAccounts(directory: dir, credentialStore: store)
        #expect(lockedScan.accounts.isEmpty)
        #expect(lockedScan.hasLockedCredentials)
    }

    @Test
    func `multi-account hostLabel disambiguates duplicate providers by email, region, or short ID`() {
        let claudeA = makeSampleManagedModelFile(objectId: "aaaa1111", provider: "anthropic", email: "alice@example.com")
        let claudeB = makeSampleManagedModelFile(objectId: "bbbb2222", provider: "anthropic", email: "bob@example.com")
        let claudeDup = makeSampleManagedModelFile(objectId: "cccc3333", provider: "anthropic", email: "alice@example.com")
        let kimiCN = makeSampleManagedModelFile(objectId: "dddd4444", provider: "kimi-code", region: "china")
        let kimiGlobal = makeSampleManagedModelFile(objectId: "eeee5555", provider: "kimi-code", region: "global")
        let singleChatGPT = makeSampleManagedModelFile(objectId: "ffff6666", provider: "chatgpt", email: "solo@example.com")

        let all = [claudeA, claudeB, claudeDup, kimiCN, kimiGlobal, singleChatGPT]

        #expect(KeyboardSubscriptionScanner.hostLabel(for: singleChatGPT, among: all, provider: .chatGPT) == "ChatGPT")
        #expect(KeyboardSubscriptionScanner.hostLabel(for: claudeB, among: all, provider: .claude) == "Claude (bob@example.com)")
        #expect(KeyboardSubscriptionScanner.hostLabel(for: claudeA, among: all, provider: .claude) == "Claude (alice@example.com #aaaa)")
        #expect(KeyboardSubscriptionScanner.hostLabel(for: claudeDup, among: all, provider: .claude) == "Claude (alice@example.com #cccc)")
        let cnLabel = KeyboardSubscriptionScanner.hostLabel(for: kimiCN, among: all, provider: .kimiCode)
        let globalLabel = KeyboardSubscriptionScanner.hostLabel(for: kimiGlobal, among: all, provider: .kimiCode)
        #expect(cnLabel != globalLabel)
        #expect(cnLabel.hasPrefix("Kimi Code ("))
        #expect(globalLabel.hasPrefix("Kimi Code ("))
    }

    @Test
    func `auto-best-model router picks fast text models`() {
        let googleAccount = makeSampleAccount(
            provider: .googleAIUltra,
            models: [
                makeSampleModel("gemini-3.5-pro"),
                makeSampleModel("gemini-3.5-flash-lite"),
            ],
        )
        let googlePlan = KeyboardModelRouter.selectPlan(for: googleAccount)
        #expect(googlePlan.wireProtocol == .googleInteractions)
        #expect(googlePlan.modelIdentifier == "gemini-3.5-flash-lite")

        let orAccount = makeSampleAccount(
            provider: .openRouter,
            models: [
                makeSampleModel("anthropic/claude-opus-4.6"),
                makeSampleModel("anthropic/claude-haiku-4.5"),
            ],
        )
        let orPlan = KeyboardModelRouter.selectPlan(for: orAccount)
        #expect(orPlan.wireProtocol == .openAIChatCompletions)
        #expect(orPlan.modelIdentifier == "anthropic/claude-haiku-4.5")

        // Claude picks Haiku over Opus; ChatGPT picks nano/mini on Responses API; Kimi Code picks k3.2-flash.
        let claudeAccount = makeSampleAccount(
            provider: .claude,
            models: [
                makeSampleModel("claude-opus-4-6"),
                makeSampleModel("claude-haiku-4-5"),
            ],
        )
        let claudePlan = KeyboardModelRouter.selectPlan(for: claudeAccount)
        #expect(claudePlan.wireProtocol == .anthropicMessages)
        #expect(claudePlan.modelIdentifier == "claude-haiku-4-5")

        let chatGPTAccount = makeSampleAccount(
            provider: .chatGPT,
            models: [
                makeSampleModel("gpt-5.4"),
                makeSampleModel("gpt-5.4-mini"),
            ],
        )
        let chatGPTPlan = KeyboardModelRouter.selectPlan(for: chatGPTAccount, hasKWWKCredentials: false)
        #expect(chatGPTPlan.wireProtocol == .openAIResponses)
        #expect(chatGPTPlan.modelIdentifier == "gpt-5.4-mini")
        #expect(chatGPTPlan.lowReasoningEffort)

        let kimiAccount = makeSampleAccount(
            provider: .kimiCode,
            models: [
                makeSampleModel("kimi-for-coding"),
                makeSampleModel("k3.2-flash"),
            ],
        )
        let kimiPlan = KeyboardModelRouter.selectPlan(for: kimiAccount, hasKWWKCredentials: true)
        #expect(kimiPlan.wireProtocol == .anthropicMessages)
        #expect(kimiPlan.modelIdentifier == "k3.2-flash")
    }

    // MARK: - Text actions

    @Test
    func `text actions report timeout, offline and usage limit, and retry once after 401 OAuth refresh`() async throws {
        let store = KeyboardMemoryCredentialStore()
        let claudeAccount = makeSampleAccount(id: "claude-acct", provider: .claude)
        try store.save(makeSampleStoredCredential(provider: "anthropic", access: "stale-token", refresh: "valid-refresh"), for: "claude-acct")

        // 1. Timeout.
        let slowService = KeyboardTextActionService(
            credentialManager: KeyboardCredentialManager(store: store, lockDirectory: nil),
            timeoutSeconds: 0.05,
            httpExecutor: { _ in
                try await Task.sleep(for: .milliseconds(500))
                let resp = HTTPURLResponse(url: URL(string: "https://api.anthropic.com")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
        )
        let timedOut = await slowService.edit("keep my words", instructions: "instructions", account: claudeAccount)
        #expect(timedOut == .failure(.timedOut))

        // 2. Offline.
        let offlineService = KeyboardTextActionService(
            credentialManager: KeyboardCredentialManager(store: store, lockDirectory: nil),
            httpExecutor: { _ in throw URLError(.notConnectedToInternet) },
        )
        let offline = await offlineService.edit("offline draft", instructions: "instructions", account: claudeAccount)
        #expect(offline == .failure(.offline))

        // 3. Usage limit.
        let quotaService = KeyboardTextActionService(
            credentialManager: KeyboardCredentialManager(store: store, lockDirectory: nil),
            httpExecutor: { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
        )
        let quota = await quotaService.edit("quota draft", instructions: "instructions", account: claudeAccount)
        #expect(quota == .failure(.usageLimit))

        // 4. 401 triggers single OAuth refresh and repeats the request.
        let refreshCalls = OSAllocatedUnfairLock(initialState: 0)
        let credManager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                refreshCalls.withLock { $0 += 1 }
                let json = """
                {"access_token":"fresh-token","refresh_token":"fresh-refresh","expires_in":3600}
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let retryService = KeyboardTextActionService(
            credentialManager: credManager,
            httpExecutor: { request in
                let attempt = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer stale-token")
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token")
                let body = """
                {"content":[{"type":"text","text":"A clean sentence."}]}
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), resp)
            },
        )

        let retried = await retryService.edit("um a clean sentence", instructions: "instructions", account: claudeAccount)
        #expect(retried == .success("A clean sentence."))
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(attempts.withLock { $0 } == 2)
        #expect(try store.credential(for: "claude-acct")?.tokens?.access == "fresh-token")
    }

    @Test
    @MainActor
    func `DataMaintenance reset clears keyboard App Group artifacts and keyboard preferences`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-kb-reset-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let lib = root.appendingPathComponent("Library", isDirectory: true)
        let tmp = root.appendingPathComponent("tmp", isDirectory: true)
        let db = root.appendingPathComponent("db", isDirectory: true)
        let cloudDir = root.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
        let subDir = root.appendingPathComponent("AppGroup/Models/Subscriptions", isDirectory: true)
        let lockDir = root.appendingPathComponent("AppGroup/Locks", isDirectory: true)
        let kbDir = root.appendingPathComponent("AppGroup/Keyboard", isDirectory: true)
        for dir in [docs, lib, tmp, db, cloudDir, subDir, lockDir, kbDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let wav = kbDir.appendingPathComponent("recovery.wav")
        let txt = kbDir.appendingPathComponent("recovery.txt")
        try Data("wav".utf8).write(to: wav)
        try Data("txt".utf8).write(to: txt)

        let stdSuite = "fd-kb-reset-std-\(UUID().uuidString)"
        let kbSuite = "fd-kb-reset-grp-\(UUID().uuidString)"
        let stdDefaults = UserDefaults(suiteName: stdSuite)!
        let kbDefaults = UserDefaults(suiteName: kbSuite)!
        defer {
            stdDefaults.removePersistentDomain(forName: stdSuite)
            kbDefaults.removePersistentDomain(forName: kbSuite)
        }

        KeyboardPreferences.setTranscriptionAccountID("acct-openrouter", in: kbDefaults)
        KeyboardPreferences.setTextActionAccount(.account("acct-claude"), in: kbDefaults)
        KeyboardPreferences.accept(.openRouter, for: .speech, in: kbDefaults)
        kbDefaults.set("acct-former", forKey: KeyboardPreferences.formerAccountIDKey)
        kbDefaults.set(true, forKey: KeyboardPreferences.formerConsentKey)
        KeyboardPreferences.recordExtensionObservation(hasFullAccess: true, in: kbDefaults, notify: false)

        DataMaintenance.resetHooksForTesting()
        defer { DataMaintenance.resetHooksForTesting() }

        let terminated = OSAllocatedUnfairLock(initialState: false)
        DataMaintenance.appGroupCloudModelsURL = { cloudDir }
        DataMaintenance.appGroupSubscriptionAccountsURL = { subDir }
        DataMaintenance.appGroupSubscriptionLocksURL = { lockDir }
        DataMaintenance.appGroupKeyboardURL = { kbDir }
        DataMaintenance.appGroupKeyboardDefaults = { kbDefaults }
        DataMaintenance.terminationHandler = { terminated.withLock { $0 = true } }
        DataMaintenance.resetTargetsProvider = {
            .init(
                documents: [docs],
                library: [lib],
                temporary: tmp,
                databaseDir: db,
                defaults: stdDefaults,
                domain: stdSuite,
                cleanCaches: {},
                legacyDatabaseReset: {},
            )
        }

        await DataMaintenance.reset()

        #expect(terminated.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        #expect(!FileManager.default.fileExists(atPath: txt.path))
        for key in KeyboardPreferences.allKeys {
            #expect(kbDefaults.object(forKey: key) == nil, "\(key) is still there")
        }
    }

    // MARK: - The input view controller

    #if !targetEnvironment(macCatalyst)
        @Test
        @MainActor
        func `FlowDownKeyboardInputViewController enables UIInputView self-sizing and locks height to 272 pt on mount`() {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
            let hostVC = UIViewController()
            hostVC.traitOverrides.verticalSizeClass = .regular
            window.rootViewController = hostVC
            hostVC.loadViewIfNeeded()
            hostVC.view.frame = window.bounds

            let vc = FlowDownKeyboardInputViewController()
            vc.traitOverrides.verticalSizeClass = .regular
            hostVC.addChild(vc)
            vc.loadViewIfNeeded()
            vc.view.translatesAutoresizingMaskIntoConstraints = false
            hostVC.view.addSubview(vc.view)
            NSLayoutConstraint.activate([
                vc.view.leadingAnchor.constraint(equalTo: hostVC.view.leadingAnchor),
                vc.view.trailingAnchor.constraint(equalTo: hostVC.view.trailingAnchor),
                vc.view.bottomAnchor.constraint(equalTo: hostVC.view.bottomAnchor),
            ])
            vc.didMove(toParent: hostVC)
            vc.beginAppearanceTransition(true, animated: false)
            hostVC.view.setNeedsLayout()
            hostVC.view.layoutIfNeeded()
            vc.endAppearanceTransition()

            #expect(vc.inputView?.allowsSelfSizing == true)
            #expect((vc.view as? UIInputView)?.allowsSelfSizing == true)
            #expect(vc.keyboardView.bounds.height == KeyboardLayoutMetrics.portraitTotalHeight)
            let fitted = vc.view.systemLayoutSizeFitting(
                CGSize(width: 393, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel,
            )
            #expect(fitted.height == KeyboardLayoutMetrics.portraitTotalHeight)

            vc.beginAppearanceTransition(false, animated: false)
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()
            vc.endAppearanceTransition()
            window.rootViewController = nil
        }
    #endif

    @Test
    @MainActor
    func `UITextDocumentProxyAdapter safely no-ops when underlying proxy is nil`() {
        let adapter = UITextDocumentProxyAdapter { nil }
        adapter.insertText("ignored")
        adapter.deleteBackward()

        #expect(adapter.hasText == false)
        #expect(adapter.documentContextBeforeInput == nil)
        #expect(adapter.selectedText == nil)
        #expect(adapter.returnKeyType == .default)

        let sm = KeyboardStateMachine()
        sm.insertKey(" ", using: adapter)
        sm.deleteKey(using: adapter)
        sm.insertSpoken("ignored", using: adapter)
        #expect(sm.beginEditing(.tidy, using: adapter) == nil)
    }

    // MARK: - Keychain, lock and renewal

    @Test
    func `KeyboardKeychainCredentialStore validates AppIdentifierPrefix and surfaces deviceLocked without mutating storage`() throws {
        for invalid in [nil, "", "   ", "$(AppIdentifierPrefix)", "$(AppIdentifierPrefix).", "964G86XT2P"] {
            #expect(KeyboardKeychainCredentialStore.resolvedSharedAccessGroup(rawPrefix: invalid) == nil)
        }

        let resolved = KeyboardKeychainCredentialStore.resolvedSharedAccessGroup(rawPrefix: "964G86XT2P.")
        let resolvedTrimmed = KeyboardKeychainCredentialStore.resolvedSharedAccessGroup(rawPrefix: " 964G86XT2P. ")
        #if targetEnvironment(macCatalyst)
            #expect(resolved == nil)
            #expect(resolvedTrimmed == nil)
        #else
            #expect(resolved == "964G86XT2P.wiki.qaq.flow.subscription")
            #expect(resolvedTrimmed == "964G86XT2P.wiki.qaq.flow.subscription")
        #endif

        let mockOps = MockKeyboardKeychainOperations()
        let store = KeyboardKeychainCredentialStore(
            service: KeyboardKeychainCredentialStore.serviceName,
            accessGroup: "964G86XT2P.wiki.qaq.flow.subscription",
            keychain: mockOps,
        )
        let seeded = makeSampleStoredCredential(provider: "anthropic", access: "acc-locked", refresh: "ref-locked")
        mockOps.seed(
            service: KeyboardKeychainCredentialStore.serviceName,
            accessGroup: "964G86XT2P.wiki.qaq.flow.subscription",
            account: "acct-locked/credential",
            data: try JSONEncoder().encode(seeded),
        )

        mockOps.setCopyMatchingErrorStatus(errSecInteractionNotAllowed)
        #expect(throws: KeyboardCredentialError.deviceLocked) {
            _ = try store.credential(for: "Acct-Locked")
        }
        #expect(mockOps.addCount == 0)
        #expect(mockOps.updateCount == 0)

        // Unlocking returns the untouched credential intact.
        mockOps.setCopyMatchingErrorStatus(nil)
        #expect(try store.credential(for: "Acct-Locked") == seeded)
    }

    @Test
    func `SubscriptionCredential and KeyboardStoredCredential round-trip all fields including earliestRefreshAt and extras`() throws {
        let expiresAt = Date(timeIntervalSince1970: 1_800_003_600)
        let earliestRefreshAt = Date(timeIntervalSince1970: 1_800_000_500)
        let savedAt = Date(timeIntervalSince1970: 1_799_999_000)

        let kwwk = OAuthCredentials(
            access: "full-access-token",
            refresh: "full-refresh-token",
            expires: Int64(expiresAt.timeIntervalSince1970 * 1000),
            extras: [
                "nullVal": .null,
                "boolVal": .bool(true),
                "intVal": .int(42),
                "doubleVal": .double(3.5),
                "endpoint": .string("https://api.individual.githubcopilot.com"),
                "list": .array([.string("a"), .int(1)]),
                "nested": .object(["count": .int(3), "ok": .bool(false)]),
            ],
        )
        let original = SubscriptionCredential(
            tokens: SubscriptionCredential.Tokens(
                access: "full-access-token",
                refresh: "full-refresh-token",
                expiresAt: expiresAt,
                earliestRefreshAt: earliestRefreshAt,
                scopes: ["openid", "profile", "offline_access"],
            ),
            idToken: "id-token-payload",
            clientID: "client-full-id",
            subject: "subject-full-id",
            savedAt: savedAt,
            provider: "google-ai-ultra",
            kwwkCredentials: kwwk,
            kwwkStoreID: "google-ai-ultra",
        )

        let encodedFromMain = try JSONEncoder().encode(original)
        let decodedInKeyboard = try JSONDecoder().decode(KeyboardStoredCredential.self, from: encodedFromMain)

        #expect(decodedInKeyboard.tokens?.access == "full-access-token")
        #expect(decodedInKeyboard.tokens?.refresh == "full-refresh-token")
        #expect(decodedInKeyboard.tokens?.expiresAt == expiresAt)
        #expect(decodedInKeyboard.tokens?.earliestRefreshAt == earliestRefreshAt)
        #expect(decodedInKeyboard.tokens?.scopes == ["openid", "profile", "offline_access"])
        #expect(decodedInKeyboard.idToken == "id-token-payload")
        #expect(decodedInKeyboard.clientID == "client-full-id")
        #expect(decodedInKeyboard.subject == "subject-full-id")
        #expect(decodedInKeyboard.savedAt == savedAt)
        #expect(decodedInKeyboard.provider == "google-ai-ultra")
        #expect(decodedInKeyboard.kwwkStoreID == "google-ai-ultra")
        #expect(decodedInKeyboard.kwwkCredentials?.extras["nullVal"] == .null)
        #expect(decodedInKeyboard.kwwkCredentials?.extras["boolVal"] == .bool(true))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["intVal"] == .int(42))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["doubleVal"] == .double(3.5))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["endpoint"] == .string("https://api.individual.githubcopilot.com"))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["list"] == .array([.string("a"), .int(1)]))
        #expect(decodedInKeyboard.kwwkCredentials?.extras["nested"] == .object(["count": .int(3), "ok": .bool(false)]))

        let reencodedFromKeyboard = try JSONEncoder().encode(decodedInKeyboard)
        let decodedBackInMain = try JSONDecoder().decode(SubscriptionCredential.self, from: reencodedFromKeyboard)
        #expect(decodedBackInMain == original)
    }

    @Test
    func `KeyboardCrossProcessLock matches SubscriptionCrossProcessLock filename and enforces mutual exclusion across concurrent tasks`() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-lock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for accountID in ["ACCT-123", "User/Email@Example.com:42", "a_b-c", "UPPER CASE!@#"] {
            let kbURL = KeyboardCrossProcessLock.lockFileURL(for: accountID, in: dir)
            let appURL = SubscriptionCrossProcessLock.lockFileURL(for: accountID, in: dir)
            #expect(kbURL == appURL)
            #expect(kbURL.lastPathComponent.hasPrefix("subscription-"))
            #expect(kbURL.lastPathComponent.hasSuffix(".lock"))
        }
        #expect(
            KeyboardCrossProcessLock.lockFileURL(for: "User/Email@Example.com:42", in: dir).lastPathComponent
                == "subscription-user_email_example_com_42.lock",
        )

        struct Metrics: Sendable {
            var active = 0
            var maxActive = 0
            var completed = 0
        }
        let metrics = OSAllocatedUnfairLock(initialState: Metrics())
        let firstEntered = AsyncLatch()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await SubscriptionCrossProcessLock.withAccountLock(
                    accountID: "shared-race",
                    directory: dir,
                    timeout: .seconds(5),
                ) {
                    metrics.withLock { m in
                        m.active += 1
                        m.maxActive = max(m.maxActive, m.active)
                    }
                    firstEntered.signal()
                    try await Task.sleep(for: .milliseconds(60))
                    metrics.withLock { m in
                        m.active -= 1
                        m.completed += 1
                    }
                }
            }
            for _ in 0 ..< 2 {
                group.addTask {
                    await firstEntered.wait()
                    try await KeyboardCrossProcessLock.withAccountLock(
                        accountID: "shared-race",
                        directory: dir,
                        timeout: .seconds(5),
                    ) {
                        metrics.withLock { m in
                            m.active += 1
                            m.maxActive = max(m.maxActive, m.active)
                        }
                        try await Task.sleep(for: .milliseconds(30))
                        metrics.withLock { m in
                            m.active -= 1
                            m.completed += 1
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        let result = metrics.withLock { $0 }
        #expect(result.completed == 3)
        #expect(result.active == 0)
        #expect(result.maxActive == 1)
    }

    @Test
    func `CAS anti-resurrection prevents signed-out deletion resurrection and prevents stale refresh or terminal error from overwriting newer login`() async throws {
        // Case 1: Credential deleted while OAuth refresh is in flight -> must NOT resurrect deleted entry.
        do {
            let store = KeyboardMemoryCredentialStore()
            let expired = makeSampleStoredCredential(
                provider: "anthropic",
                access: "old-access",
                refresh: "refresh-old",
                expiresAt: Date.now.addingTimeInterval(-60),
            )
            try store.save(expired, for: "acct-cas-del")

            let refreshEntered = AsyncLatch()
            let allowReturn = AsyncLatch()
            let persisted = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    refreshEntered.signal()
                    await allowReturn.wait()
                    let json = #"{"access_token":"ghost-access","refresh_token":"ghost-refresh","expires_in":3600}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(json.utf8), resp)
                },
                onStatePersisted: { persisted.withLock { $0 += 1 } },
            )

            let refreshTask = Task {
                try await manager.validCredential(for: "acct-cas-del", provider: .claude)
            }
            await refreshEntered.wait()
            store.removeCredential(for: "acct-cas-del")
            allowReturn.signal()

            await #expect(throws: KeyboardCredentialError.signInRequired) {
                _ = try await refreshTask.value
            }
            #expect(try store.credential(for: "acct-cas-del") == nil)
            #expect(persisted.withLock { $0 } == 0)
        }

        // Case 2: Credential replaced by newer login while stale refresh succeeds -> must NOT overwrite newer login.
        do {
            let store = KeyboardMemoryCredentialStore()
            let expired = makeSampleStoredCredential(
                provider: "anthropic",
                access: "old-access",
                refresh: "refresh-old",
                expiresAt: Date.now.addingTimeInterval(-60),
            )
            let newer = makeSampleStoredCredential(
                provider: "anthropic",
                access: "access-new",
                refresh: "refresh-new",
                expiresAt: Date.now.addingTimeInterval(7200),
            )
            try store.save(expired, for: "acct-cas-swap")

            let refreshEntered = AsyncLatch()
            let allowReturn = AsyncLatch()
            let persisted = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    refreshEntered.signal()
                    await allowReturn.wait()
                    let json = #"{"access_token":"stale-rotated","refresh_token":"stale-refresh","expires_in":3600}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(json.utf8), resp)
                },
                onStatePersisted: { persisted.withLock { $0 += 1 } },
            )

            let refreshTask = Task {
                try await manager.validCredential(for: "acct-cas-swap", provider: .claude)
            }
            await refreshEntered.wait()
            try store.save(newer, for: "acct-cas-swap")
            allowReturn.signal()

            let resolved = try await refreshTask.value
            #expect(resolved.tokens?.access == "access-new")
            #expect(resolved.tokens?.refresh == "refresh-new")
            #expect(try store.credential(for: "acct-cas-swap")?.tokens?.access == "access-new")
            #expect(try store.credential(for: "acct-cas-swap")?.tokens?.refresh == "refresh-new")
            #expect(persisted.withLock { $0 } == 0)
        }

        // Case 3: Credential replaced by newer login while stale refresh hits terminal invalid_grant -> must NOT wipe newer login.
        do {
            let store = KeyboardMemoryCredentialStore()
            let expired = makeSampleStoredCredential(
                provider: "anthropic",
                access: "old-access",
                refresh: "refresh-old",
                expiresAt: Date.now.addingTimeInterval(-60),
            )
            let newer = makeSampleStoredCredential(
                provider: "anthropic",
                access: "access-new",
                refresh: "refresh-new",
                expiresAt: Date.now.addingTimeInterval(7200),
            )
            try store.save(expired, for: "acct-cas-err")

            let refreshEntered = AsyncLatch()
            let allowReturn = AsyncLatch()
            let persisted = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    refreshEntered.signal()
                    await allowReturn.wait()
                    let json = #"{"error":"invalid_grant"}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                    return (Data(json.utf8), resp)
                },
                onStatePersisted: { persisted.withLock { $0 += 1 } },
            )

            let refreshTask = Task {
                try await manager.validCredential(for: "acct-cas-err", provider: .claude)
            }
            await refreshEntered.wait()
            try store.save(newer, for: "acct-cas-err")
            allowReturn.signal()

            let resolved = try await refreshTask.value
            #expect(resolved.tokens?.access == "access-new")
            #expect(resolved.tokens?.refresh == "refresh-new")
            #expect(try store.credential(for: "acct-cas-err")?.tokens?.refresh == "refresh-new")
            #expect(persisted.withLock { $0 } == 0)
        }
    }

    /// Whoever waits may leave, but the refresh token is used up as soon as it is sent.
    @Test(arguments: [nil, 1] as [TimeInterval?])
    func `a renewal that was sent is saved once under the lock although the caller is cancelled or out of time`(limit: TimeInterval?) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-renewal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = MockKeyboardKeychainOperations()
        let store = KeyboardKeychainCredentialStore(keychain: keychain)
        try store.save(
            makeSampleStoredCredential(provider: "anthropic", refresh: "old-refresh", expiresAt: Date.now.addingTimeInterval(-60)),
            for: "acct-renewal",
        )

        let isSent = AsyncLatch()
        let mayAnswer = OSAllocatedUnfairLock(initialState: false)
        let persisted = OSAllocatedUnfairLock(initialState: 0)
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: directory,
            httpExecutor: { request in
                isSent.signal()
                // Like a real request, this ends when its task is cancelled.
                while !mayAnswer.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let json = #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: { persisted.withLock { $0 += 1 } },
        )

        let caller = Task {
            try await manager.validCredential(
                for: "acct-renewal",
                provider: .claude,
                deadline: limit.map { Date.now.addingTimeInterval($0) },
            )
        }
        await isSent.wait()
        if limit == nil { caller.cancel() }
        await #expect(throws: (any Error).self) {
            _ = try await caller.value
        }

        // Nobody else gets to the old refresh token before the new one is saved.
        await #expect(throws: URLError.self) {
            try await KeyboardCrossProcessLock.withAccountLock(accountID: "acct-renewal", directory: directory, timeout: .milliseconds(50)) {}
        }
        mayAnswer.withLock { $0 = true }
        try await KeyboardCrossProcessLock.withAccountLock(accountID: "acct-renewal", directory: directory) {}

        let saved = try #require(try store.credential(for: "acct-renewal"))
        #expect(saved.tokens?.access == "new-access")
        #expect(saved.tokens?.refresh == "new-refresh")
        #expect(keychain.updateCount == 1)
        #expect(persisted.withLock { $0 } == 1)
    }

    @Test
    func `when iOS takes the time away, the lock is free before the keyboard may be suspended`() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-renewal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeyboardMemoryCredentialStore()
        try store.save(makeSampleStoredCredential(provider: "anthropic", refresh: "old-refresh", expiresAt: Date.now.addingTimeInterval(-60)), for: "acct-expiring")
        let isSent = AsyncLatch()
        let activity = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: directory,
            httpExecutor: { _ in
                isSent.signal()
                try await Task.sleep(for: .seconds(60))
                throw URLError(.timedOut)
            },
            onStatePersisted: {},
            backgroundActivity: { block in activity.withLock { $0 = block } },
        )

        let caller = Task { try await manager.validCredential(for: "acct-expiring", provider: .claude) }
        await isSent.wait()
        let expire = try #require(activity.withLock { $0 })
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                expire(true)
                continuation.resume()
            }
        }
        try await KeyboardCrossProcessLock.withAccountLock(accountID: "acct-expiring", directory: directory, timeout: .milliseconds(1)) {}
        await #expect(throws: (any Error).self) {
            _ = try await caller.value
        }
        #expect(try store.credential(for: "acct-expiring")?.tokens?.refresh == "old-refresh")
    }

    @Test
    func `a caller that is cancelled while it waits for the lock sends no refresh token`() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-renewal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeyboardMemoryCredentialStore()
        try store.save(makeSampleStoredCredential(provider: "anthropic", expiresAt: Date.now.addingTimeInterval(-60)), for: "acct-waiting")
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: directory,
            httpExecutor: { _ in
                requests.withLock { $0 += 1 }
                throw URLError(.notConnectedToInternet)
            },
            onStatePersisted: {},
        )

        try await KeyboardCrossProcessLock.withAccountLock(accountID: "acct-waiting", directory: directory) {
            let caller = Task { try await manager.validCredential(for: "acct-waiting", provider: .claude) }
            try await Task.sleep(for: .milliseconds(50))
            caller.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await caller.value
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(requests.withLock { $0 } == 0)
    }

    @Test
    func `Google AI Ultra missing local config returns temporarilyUnavailable and never wipes Keychain or DPoP private key`() async throws {
        let privKey = P256.Signing.PrivateKey()
        let pubRaw = privKey.publicKey.rawRepresentation
        let dpopJWK: KeyboardJSONValue = .object([
            "kty": .string("EC"),
            "crv": .string("P-256"),
            "x": .string(KeyboardCredentialManager.base64URLEncode(pubRaw.prefix(32))),
            "y": .string(KeyboardCredentialManager.base64URLEncode(pubRaw.suffix(32))),
            "d": .string(KeyboardCredentialManager.base64URLEncode(privKey.rawRepresentation)),
        ])

        let missingCases: [(String, [String: KeyboardJSONValue])] = [
            ("missing-dpop", ["clientId": .string("cid"), "clientSecret": .string("csec")]),
            ("missing-client-id", ["dpopKey": dpopJWK, "clientSecret": .string("csec")]),
            ("missing-client-secret", ["dpopKey": dpopJWK, "clientId": .string("cid")]),
        ]

        for (caseID, extras) in missingCases {
            let store = KeyboardMemoryCredentialStore()
            let original = makeSampleStoredCredential(
                provider: "google-ai-ultra",
                access: "expired-google-access",
                refresh: "google-refresh",
                expiresAt: Date.now.addingTimeInterval(-120),
                kwwkExtras: extras,
            )
            try store.save(original, for: caseID)

            let httpCalls = OSAllocatedUnfairLock(initialState: 0)
            let manager = KeyboardCredentialManager(
                store: store,
                lockDirectory: nil,
                httpExecutor: { request in
                    httpCalls.withLock { $0 += 1 }
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                onStatePersisted: {},
            )

            await #expect(throws: KeyboardCredentialError.temporarilyUnavailable) {
                _ = try await manager.validCredential(for: caseID, provider: .googleAIUltra)
            }
            #expect(httpCalls.withLock { $0 } == 0)
            let retained = try #require(try store.credential(for: caseID))
            #expect(retained == original)
            if extras["dpopKey"] != nil {
                #expect(retained.kwwkCredentials?.extras["dpopKey"] == dpopJWK)
            }
        }
    }

    @Test
    func `OAuth2 token refresh error classification distinguishes bare 401 and 403 from explicit terminal invalid_grant`() async throws {
        // Bare 401 and 403 -> .temporarilyUnavailable (never .signInExpired)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 401, data: Data()) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 401, data: Data(#"{"message":"Unauthorized"}"#.utf8)) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 403, data: Data()) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 403, data: Data(#"{"error":"invalid_grant"}"#.utf8)) == .temporarilyUnavailable)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 429, data: Data(#"{"error":"invalid_grant"}"#.utf8)) == .temporarilyUnavailable)

        // Explicit terminal error code -> .signInExpired
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 400, data: Data(#"{"error":"invalid_grant"}"#.utf8)) == .signInExpired)
        #expect(KeyboardCredentialManager.classifyRefreshError(status: 401, data: Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8)) == .signInExpired)

        // End-to-end: bare 401 on /token never wipes Keychain.
        let store = KeyboardMemoryCredentialStore()
        let original = makeSampleStoredCredential(
            provider: "anthropic",
            access: "expired-acc",
            refresh: "keep-ref",
            expiresAt: Date.now.addingTimeInterval(-60),
        )
        try store.save(original, for: "acct-bare-401")
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
            onStatePersisted: {},
        )
        await #expect(throws: KeyboardCredentialError.temporarilyUnavailable) {
            _ = try await manager.validCredential(for: "acct-bare-401", provider: .claude)
        }
        #expect(try store.credential(for: "acct-bare-401") == original)
    }

    @Test
    func `OAuth refresh preserves existing refresh_token when server returns empty string and parseExpiresInSeconds handles numeric types cleanly`() async throws {
        // parseExpiresInSeconds handles Int, Int64, Double, numeric String, and ignores Booleans.
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(Int(1800), default: 60) == 1800)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(Int64(3600), default: 60) == 3600)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(Double(900.5), default: 60) == 900.5)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds("4200", default: 60) == 4200)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(" 1234.5 ", default: 60) == 1234.5)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(NSNumber(value: true), default: 60) == 60)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(NSNumber(value: false), default: 60) == 60)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds(0, default: 60) == 60)
        #expect(KeyboardCredentialManager.parseExpiresInSeconds("not-a-number", default: 60) == 60)

        let store = KeyboardMemoryCredentialStore()
        let original = makeSampleStoredCredential(
            provider: "anthropic",
            access: "expired-acc",
            refresh: "preserved-refresh-token",
            expiresAt: Date.now.addingTimeInterval(-60),
        )
        try store.save(original, for: "acct-empty-rt")

        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                let json = #"{"access_token":"rotated-acc","refresh_token":"","expires_in":"7200"}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )

        let renewed = try await manager.validCredential(for: "acct-empty-rt", provider: .claude)
        #expect(renewed.tokens?.access == "rotated-acc")
        #expect(renewed.tokens?.refresh == "preserved-refresh-token")
        #expect(renewed.kwwkCredentials?.refresh == "preserved-refresh-token")
    }

    // MARK: - The 14 providers

    @Test
    func `all 14 providers build valid requests, endpoints, headers, and parse responses including Trae, ChatGPT reasoning guard, Kimi adaptive thinking, Google SSE, Copilot token header, WorkBuddy region parity, Claude URL, and OpenRouter 200 error`() async throws {
        // 1. Matrix check across all 14 providers.
        #expect(KeyboardSubscriptionProvider.allCases.count == 14)

        for provider in KeyboardSubscriptionProvider.allCases {
            let account = makeSampleAccount(id: "mat-\(provider.rawValue)", provider: provider)
            let cred = makeSampleStoredCredential(provider: provider.rawValue, access: "tok-\(provider.rawValue)")
            let plan = KeyboardModelRouter.selectPlan(
                for: account,
                hasKWWKCredentials: true,
            )
            let req = try KeyboardTextActionService.buildRequest(
                plan: plan,
                account: account,
                credential: cred,
                token: "tok-\(provider.rawValue)",
                instructions: "instructions",
                text: "raw dictation",
            )
            #expect(req.httpMethod == "POST")
            #expect(req.url == KeyboardTextActionService.endpointURL(for: plan, account: account, credential: cred))
            let bodyData = try #require(req.httpBody)
            let bodyJSON = try #require((try JSONSerialization.jsonObject(with: bodyData)) as? [String: Any])
            #expect((bodyJSON["model"] as? String)?.isEmpty == false)
            // The text stands alone, apart from the instructions.
            #expect(String(decoding: bodyData, as: UTF8.self).contains("\"raw dictation\""))

            let samplePayload: Data = switch plan.wireProtocol {
            case .googleInteractions:
                Data("event: content.delta\ndata: {\"event_type\":\"content.delta\",\"delta\":{\"type\":\"text\",\"text\":\"OK \(provider.rawValue)\"}}\n\nevent: interaction.completed\ndata: {}\n\n".utf8)
            case .anthropicMessages:
                Data("{\"content\":[{\"type\":\"text\",\"text\":\"OK \(provider.rawValue)\"}]}".utf8)
            case .openAIResponses:
                Data("event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"OK \(provider.rawValue)\"}\n\nevent: response.completed\ndata: {}\n\n".utf8)
            case .openAIChatCompletions:
                Data("{\"choices\":[{\"message\":{\"content\":\"OK \(provider.rawValue)\"}}]}".utf8)
            case .traeUtilsChat:
                Data("event: output\ndata: {\"response\":\"OK \(provider.rawValue)\"}\n\nevent: done\ndata: {}\n\n".utf8)
            }
            #expect(KeyboardTextActionService.extractText(from: samplePayload, wire: plan.wireProtocol) == "OK \(provider.rawValue)")
        }

        // 2. Trae llm_utils_chat envelope & SSE event: output.
        let traeAccount = makeSampleAccount(id: "trae-cn", provider: .trae, region: "china")
        var traeCred = makeSampleStoredCredential(provider: "trae", access: "trae-jwt")
        traeCred.kwwkStoreID = "trae"
        let traePlan = KeyboardModelRouter.selectPlan(for: traeAccount)
        let traeReq = try KeyboardTextActionService.buildRequest(
            plan: traePlan,
            account: traeAccount,
            credential: traeCred,
            token: "trae-jwt",
            instructions: "instructions",
            text: "hello trae",
        )
        #expect(traeReq.url?.absoluteString == "https://trae-api-cn.mchost.guru/api/agent/v3/llm_utils_chat")
        #expect(traeReq.value(forHTTPHeaderField: "Authorization") == "Cloud-IDE-JWT trae-jwt")
        let traeBody = try #require(traeReq.httpBody)
        let traeJSON = try #require(try JSONSerialization.jsonObject(with: traeBody) as? [String: Any])
        #expect(traeJSON["function"] as? String == "solo_work_remote")
        #expect(traeJSON["app_id"] as? String == "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8")
        #expect(traeJSON["stream"] as? Bool == true)
        let traeSSE = Data("event: output\ndata: {\"response\":\"Hello \"}\n\nevent: output\ndata: {\"response\":\"Trae!\"}\n\nevent: done\ndata: {}\n\n".utf8)
        #expect(KeyboardTextActionService.extractText(from: traeSSE, wire: .traeUtilsChat) == "Hello Trae!")

        // 3. ChatGPT: non-reasoning models omit "reasoning"; reasoning models include {"effort": "low"}.
        let chatCred = makeSampleStoredCredential(provider: "chatgpt")
        for nonReasoningModel in ["gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o-mini"] {
            let acct = makeSampleAccount(provider: .chatGPT, models: [makeSampleModel(nonReasoningModel)])
            let plan = KeyboardModelRouter.selectPlan(for: acct, hasKWWKCredentials: false)
            #expect(!plan.lowReasoningEffort)
            let forcedPlan = KeyboardExecutionPlan(
                provider: .chatGPT,
                modelIdentifier: nonReasoningModel,
                wireProtocol: .openAIResponses,
                lowReasoningEffort: true,
            )
            let req = try KeyboardTextActionService.buildRequest(
                plan: forcedPlan,
                account: acct,
                credential: chatCred,
                token: "tok",
                instructions: "instructions",
                text: "hi",
            )
            let reqBody = try #require(req.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
            #expect(json["reasoning"] == nil, "\(nonReasoningModel) must never send reasoning")
        }
        for reasoningModel in ["gpt-5.4-mini", "o3-mini"] {
            let acct = makeSampleAccount(provider: .chatGPT, models: [makeSampleModel(reasoningModel)])
            let plan = KeyboardModelRouter.selectPlan(for: acct, hasKWWKCredentials: false)
            #expect(plan.lowReasoningEffort)
            let req = try KeyboardTextActionService.buildRequest(
                plan: plan,
                account: acct,
                credential: chatCred,
                token: "tok",
                instructions: "instructions",
                text: "hi",
            )
            let reqBody = try #require(req.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
            let reasoning = try #require(json["reasoning"] as? [String: Any])
            #expect(reasoning["effort"] as? String == "low")
        }

        // 4. Kimi Code OAuth: max_tokens == 4096 and adaptive thinking (never max_tokens == budget_tokens).
        let kimiAcct = makeSampleAccount(provider: .kimiCode, region: "china", models: [makeSampleModel("k3.2-flash")])
        var kimiCred = makeSampleStoredCredential(provider: "kimi-code")
        kimiCred.kwwkStoreID = "kimi-coding"
        let kimiPlan = KeyboardModelRouter.selectPlan(for: kimiAcct, hasKWWKCredentials: true)
        let kimiReq = try KeyboardTextActionService.buildRequest(
            plan: kimiPlan,
            account: kimiAcct,
            credential: kimiCred,
            token: "tok",
            instructions: "instructions",
            text: "hi kimi",
        )
        let kimiBody = try #require(kimiReq.httpBody)
        let kimiJSON = try #require(try JSONSerialization.jsonObject(with: kimiBody) as? [String: Any])
        let kimiMaxTokens = try #require(kimiJSON["max_tokens"] as? Int)
        #expect(kimiMaxTokens == 4096)
        let kimiThinking = try #require(kimiJSON["thinking"] as? [String: Any])
        #expect(kimiThinking["type"] as? String == "adaptive")
        if let budget = kimiThinking["budget_tokens"] as? Int {
            #expect(kimiMaxTokens > budget)
        }

        // 5. Google AI Ultra: gemini-2.5-flash omits thinking_level; gemini-3.5-flash sets minimal; SSE parses step.delta, content.delta, and interaction.completed (skipping thoughts).
        let googleCred = makeSampleStoredCredential(provider: "google-ai-ultra")
        let g25Acct = makeSampleAccount(provider: .googleAIUltra, models: [makeSampleModel("gemini-2.5-flash")])
        let g25Plan = KeyboardModelRouter.selectPlan(for: g25Acct)
        let g25Req = try KeyboardTextActionService.buildRequest(
            plan: g25Plan,
            account: g25Acct,
            credential: googleCred,
            token: "tok",
            instructions: "instructions",
            text: "hi",
        )
        let g25Body = try #require(g25Req.httpBody)
        let g25JSON = try #require(try JSONSerialization.jsonObject(with: g25Body) as? [String: Any])
        let g25Gen = try #require(g25JSON["generation_config"] as? [String: Any])
        #expect(g25Gen["thinking_level"] == nil)

        let g35Acct = makeSampleAccount(provider: .googleAIUltra, models: [makeSampleModel("gemini-3.5-flash")])
        let g35Plan = KeyboardModelRouter.selectPlan(for: g35Acct)
        let g35Req = try KeyboardTextActionService.buildRequest(
            plan: g35Plan,
            account: g35Acct,
            credential: googleCred,
            token: "tok",
            instructions: "instructions",
            text: "hi",
        )
        let g35Body = try #require(g35Req.httpBody)
        let g35JSON = try #require(try JSONSerialization.jsonObject(with: g35Body) as? [String: Any])
        let g35Gen = try #require(g35JSON["generation_config"] as? [String: Any])
        #expect(g35Gen["thinking_level"] as? String == "minimal")

        let stepDeltaSSE = Data("""
        event: step.delta
        data: {"event_type":"step.delta","delta":{"type":"thought","text":"hidden reasoning"}}

        event: step.delta
        data: {"event_type":"step.delta","delta":{"type":"text","text":"Step "}}

        event: content.delta
        data: {"event_type":"content.delta","delta":{"type":"text","text":"Content."}}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

        """.utf8)
        #expect(KeyboardTextActionService.extractText(from: stepDeltaSSE, wire: .googleInteractions) == "Step Content.")

        let completedSSE = Data("""
        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"outputs":[{"type":"thought","text":"secret chain"},{"type":"thought_summary","text":"summary"},{"type":"text","text":"Final completed answer."}]}}

        """.utf8)
        #expect(KeyboardTextActionService.extractText(from: completedSSE, wire: .googleInteractions) == "Final completed answer.")

        // 6. GitHub Copilot refresh uses "Authorization: token <gho_...>" (NOT Bearer).
        let copilotStore = KeyboardMemoryCredentialStore()
        try copilotStore.save(
            makeSampleStoredCredential(
                provider: "github-copilot",
                access: "old-copilot",
                refresh: "gho_sample_refresh_token",
                expiresAt: Date.now.addingTimeInterval(-60),
            ),
            for: "copilot-acct",
        )
        let capturedCopilotAuth = OSAllocatedUnfairLock<String?>(initialState: nil)
        let copilotManager = KeyboardCredentialManager(
            store: copilotStore,
            lockDirectory: nil,
            httpExecutor: { request in
                capturedCopilotAuth.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
                let json = #"{"token":"fresh-copilot-tok","expires_at":2000000000,"endpoints":{"api":"https://api.business.githubcopilot.com"}}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )
        let refreshedCopilot = try await copilotManager.validCredential(for: "copilot-acct", provider: .githubCopilot)
        #expect(capturedCopilotAuth.withLock { $0 } == "token gho_sample_refresh_token")
        #expect(refreshedCopilot.tokens?.access == "fresh-copilot-tok")
        #expect(refreshedCopilot.kwwkCredentials?.extras["endpoint"]?.stringValue == "https://api.business.githubcopilot.com")

        // 7. WorkBuddy China vs Global URL & headers agree consistently.
        let wbChinaByRegion = makeSampleAccount(provider: .workBuddy, region: "china")
        var wbChinaRegionCred = makeSampleStoredCredential(provider: "workbuddy")
        wbChinaRegionCred.kwwkStoreID = nil
        let wbPlan = KeyboardModelRouter.selectPlan(for: wbChinaByRegion)
        let wbCNReq1 = try KeyboardTextActionService.buildRequest(
            plan: wbPlan,
            account: wbChinaByRegion,
            credential: wbChinaRegionCred,
            token: "tok",
            instructions: "instructions",
            text: "hi",
        )
        #expect(wbCNReq1.url?.absoluteString == "https://copilot.tencent.com/v2/chat/completions")
        #expect(wbCNReq1.value(forHTTPHeaderField: "X-Domain") == "copilot.tencent.com")
        #expect(wbCNReq1.value(forHTTPHeaderField: "X-Agent-Type") == nil)

        let wbChinaByStoreID = makeSampleAccount(provider: .workBuddy, region: nil)
        var wbChinaStoreCred = makeSampleStoredCredential(provider: "workbuddy")
        wbChinaStoreCred.kwwkStoreID = "workbuddy"
        let wbCNReq2 = try KeyboardTextActionService.buildRequest(
            plan: wbPlan,
            account: wbChinaByStoreID,
            credential: wbChinaStoreCred,
            token: "tok",
            instructions: "instructions",
            text: "hi",
        )
        #expect(wbCNReq2.url?.absoluteString == "https://copilot.tencent.com/v2/chat/completions")
        #expect(wbCNReq2.value(forHTTPHeaderField: "X-Domain") == "copilot.tencent.com")
        #expect(wbCNReq2.value(forHTTPHeaderField: "X-Agent-Type") == nil)

        let wbGlobal = makeSampleAccount(provider: .workBuddy, region: "global")
        var wbGlobalCred = makeSampleStoredCredential(provider: "workbuddy")
        wbGlobalCred.kwwkStoreID = "workbuddy-intl"
        let wbGlobalReq = try KeyboardTextActionService.buildRequest(
            plan: wbPlan,
            account: wbGlobal,
            credential: wbGlobalCred,
            token: "tok",
            instructions: "instructions",
            text: "hi",
        )
        #expect(wbGlobalReq.url?.absoluteString == "https://www.workbuddy.ai/v2/chat/completions")
        #expect(wbGlobalReq.value(forHTTPHeaderField: "X-Domain") == "www.workbuddy.ai")
        #expect(wbGlobalReq.value(forHTTPHeaderField: "X-Agent-Type") == "main")

        // 8. Claude OAuth URL has no ?beta=true and carries required headers.
        let claudeAcct = makeSampleAccount(provider: .claude)
        let claudeCred = makeSampleStoredCredential(provider: "anthropic")
        let claudePlan = KeyboardModelRouter.selectPlan(for: claudeAcct)
        let claudeReq = try KeyboardTextActionService.buildRequest(
            plan: claudePlan,
            account: claudeAcct,
            credential: claudeCred,
            token: "claude-tok",
            instructions: "instructions",
            text: "hi claude",
        )
        #expect(claudeReq.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(claudeReq.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(claudeReq.value(forHTTPHeaderField: "anthropic-beta") == "claude-code-20250219,oauth-2025-04-20")
        #expect(claudeReq.value(forHTTPHeaderField: "x-app") == "cli")
        #expect(claudeReq.value(forHTTPHeaderField: "Authorization") == "Bearer claude-tok")

        // 9. OpenRouter HTTP 200 embedded 402 error classifies as .usageLimit.
        let orStore = KeyboardMemoryCredentialStore()
        let orAcct = makeSampleAccount(id: "or-acct", provider: .openRouter)
        try orStore.save(makeSampleStoredCredential(provider: "openrouter", access: "or-tok", refresh: nil), for: "or-acct")
        let orService = KeyboardTextActionService(
            credentialManager: KeyboardCredentialManager(store: orStore, lockDirectory: nil),
            httpExecutor: { request in
                let body = #"{"error":{"code":402,"message":"Insufficient credits"}}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), resp)
            },
        )
        let orOutcome = await orService.edit("raw openrouter", instructions: "instructions", account: orAcct)
        #expect(orOutcome == .failure(.usageLimit))

        // 10. Dynamic appUserAgent returns non-empty FlowDown/<version>.
        let ua = KeyboardTextActionService.appUserAgent
        #expect(ua.hasPrefix("FlowDown/"))
        #expect(ua.count > "FlowDown/".count)
    }

    @Test
    func `HTTP 403 fails without triggering OAuth refresh or mutating Keychain`() async throws {
        let store = KeyboardMemoryCredentialStore()
        let original = makeSampleStoredCredential(provider: "anthropic", access: "valid-token", refresh: "valid-refresh")
        try store.save(original, for: "claude-403")
        let account = makeSampleAccount(id: "claude-403", provider: .claude)

        let refreshCount = OSAllocatedUnfairLock(initialState: 0)
        let persistedCount = OSAllocatedUnfairLock(initialState: 0)
        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                refreshCount.withLock { $0 += 1 }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            },
            onStatePersisted: { persistedCount.withLock { $0 += 1 } },
        )
        let service = KeyboardTextActionService(
            credentialManager: manager,
            httpExecutor: { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"error":{"type":"permission_error"}}"#.utf8), resp)
            },
        )

        let outcome = await service.edit("keep untouched", instructions: "instructions", account: account)
        #expect(outcome == .failure(.failed))
        #expect(refreshCount.withLock { $0 } == 0)
        #expect(persistedCount.withLock { $0 } == 0)
        #expect(try store.credential(for: "claude-403") == original)
    }

    @Test
    func `one deadline covers a slow OAuth refresh and the slow request after it`() async throws {
        let store = KeyboardMemoryCredentialStore()
        try store.save(
            makeSampleStoredCredential(
                provider: "anthropic",
                access: "expired-tok",
                refresh: "valid-ref",
                expiresAt: Date.now.addingTimeInterval(-60),
            ),
            for: "claude-deadline",
        )
        let account = makeSampleAccount(id: "claude-deadline", provider: .claude)

        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                try await Task.sleep(for: .milliseconds(160))
                let json = #"{"access_token":"fresh-tok","refresh_token":"valid-ref","expires_in":3600}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )

        // Total budget is 0.30s; the refresh takes 0.16s and the request 0.24s.
        // Individually each is < 0.30s, so only a shared deadline forces .timedOut promptly.
        let service = KeyboardTextActionService(
            credentialManager: manager,
            timeoutSeconds: 0.30,
            httpExecutor: { request in
                try await Task.sleep(for: .milliseconds(240))
                let body = #"{"content":[{"type":"text","text":"Should have timed out"}]}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), resp)
            },
        )

        let start = ContinuousClock.now
        let outcome = await service.edit("shared deadline draft", instructions: "instructions", account: account)
        let elapsed = start.duration(to: ContinuousClock.now)

        #expect(outcome == .failure(.timedOut))
        #expect(elapsed < .milliseconds(550))
    }

    // MARK: - Audio capture, speech and setup

    @Test
    @MainActor
    func `WebViewAudioCapture resolves handshake on stopCapture and deinit, ignores orphan started messages, restricts URLs to https capture origin, and avoids audio session deactivation before start`() async throws {
        func failureReason(_ result: Result<Void, KeyboardAudioCaptureFailure>) -> KeyboardAudioCaptureFailure? {
            if case let .failure(reason) = result { return reason }
            return nil
        }

        // 1. stopCapture() resolves pending beginHandshakeForTesting() immediately without hang or leak.
        let capture = WebViewAudioCapture()
        let handshakeTask = Task { @MainActor in
            await capture.beginHandshakeForTesting(timeoutSeconds: 10.0)
        }
        let registered = await waitUntil { capture.hasPendingHandshakeForTesting }
        #expect(registered)
        capture.stopCapture()
        let stopResult = await handshakeTask.value
        #expect(failureReason(stopResult) == .suspendedBySystem)
        #expect(!capture.hasPendingHandshakeForTesting)
        #expect(!capture.isCapturing)
        #expect(!capture.isHeartbeatActiveForTesting)

        // 2. deinit resolves any pending continuation cleanly without continuation misuse.
        let deinitResult: Result<Void, KeyboardAudioCaptureFailure> = await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                var ephemeral: WebViewAudioCapture? = WebViewAudioCapture()
                _ = ephemeral?.registerHandshakeContinuationForTesting(continuation)
                ephemeral = nil
            }
        }
        #expect(failureReason(deinitResult) == .suspendedBySystem)

        // 3. Late/orphan "started" with mismatched or idle sessionId is ignored and never starts heartbeat.
        capture.handleScriptMessageBody(["type": "started", "sessionId": 999])
        #expect(!capture.isCapturing)
        #expect(!capture.isHeartbeatActiveForTesting)

        let mismatchTask = Task { @MainActor in
            await capture.beginHandshakeForTesting(timeoutSeconds: 5.0)
        }
        #expect(await waitUntil { capture.hasPendingHandshakeForTesting })
        let activeID = try #require(capture.activeSessionID)
        capture.handleScriptMessageBody(["type": "started", "sessionId": activeID + 10])
        #expect(capture.hasPendingHandshakeForTesting)
        #expect(!capture.isCapturing)
        #expect(!capture.isHeartbeatActiveForTesting)
        capture.stopCapture()
        #expect(failureReason(await mismatchTask.value) == .suspendedBySystem)

        // 4. URL and origin policy strictly requires https on flowdown-keyboard.invalid (or about:blank).
        #expect(WebViewAudioCapture.isAllowedCaptureURL(URL(string: "https://flowdown-keyboard.invalid/")!))
        #expect(WebViewAudioCapture.isAllowedCaptureURL(URL(string: "about:blank")!))
        #expect(!WebViewAudioCapture.isAllowedCaptureURL(URL(string: "http://flowdown-keyboard.invalid/")!))
        #expect(!WebViewAudioCapture.isAllowedCaptureURL(URL(string: "https://example.com/")!))
        #expect(!WebViewAudioCapture.isAllowedCaptureURL(URL(string: "https://evil.flowdown-keyboard.invalid/")!))
        #expect(WebViewAudioCapture.isAllowedMediaOrigin(protocol: "https", host: "flowdown-keyboard.invalid"))
        #expect(!WebViewAudioCapture.isAllowedMediaOrigin(protocol: "http", host: "flowdown-keyboard.invalid"))
        #expect(!WebViewAudioCapture.isAllowedMediaOrigin(protocol: "https", host: "example.com"))

        // 5. stopCapture() before any start never activates audio session.
        let untouched = WebViewAudioCapture()
        untouched.stopCapture()
        #expect(!untouched.didActivateAudioSessionForTesting)
    }

    @Test
    func `SystemSpeechTranscriber preferredSpeechLocale maps regionless zh-Hans and zh-Hant to regional Chinese locales instead of English`() {
        let supported = Set(["en-US", "zh-CN", "zh-TW", "zh-HK", "ja-JP"].map(Locale.init(identifier:)))

        let hans = SystemSpeechTranscriber.preferredSpeechLocale(
            preferredLanguages: ["zh-Hans", "en-US"],
            currentLocale: Locale(identifier: "en_US"),
            supportedLocales: supported,
        )
        #expect(hans.identifier == "zh-CN")

        let hantTW = SystemSpeechTranscriber.preferredSpeechLocale(
            preferredLanguages: ["zh-Hant", "en-US"],
            currentLocale: Locale(identifier: "en_US"),
            supportedLocales: supported,
        )
        #expect(hantTW.identifier == "zh-TW")

        let hantHK = SystemSpeechTranscriber.preferredSpeechLocale(
            preferredLanguages: ["zh-Hant", "en-US"],
            currentLocale: Locale(identifier: "en_HK"),
            supportedLocales: supported,
        )
        #expect(hantHK.identifier == "zh-HK")
    }

    @Test
    func `KeyboardWAVRecorder enforces even-aligned maxPCMByteCount cap and handles unaligned odd-offset slices`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-kb-wav-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeyboardRecoveryStore(directoryURL: dir)
        let wavURL = try #require(store.recordingURL)

        // Odd cap 1001 rounds down to even-aligned 1000 bytes.
        let recorder = try KeyboardWAVRecorder(fileURL: wavURL, patchIntervalSeconds: 0.0, maxPCMByteCount: 1001)
        recorder.appendPCM16(Data(repeating: 0x11, count: 600))
        #expect(!recorder.isAtCapacity)
        #expect(recorder.writtenPCMByteCount == 600)

        recorder.appendPCM16(Data(repeating: 0x22, count: 600))
        #expect(recorder.isAtCapacity)
        #expect(recorder.writtenPCMByteCount == 1000)
        #expect(recorder.writtenPCMByteCount.isMultiple(of: 2))

        recorder.appendPCM16(Data(repeating: 0x33, count: 600))
        #expect(recorder.writtenPCMByteCount == 1000)
        recorder.finish()

        let finalData = try Data(contentsOf: wavURL)
        #expect(finalData.count == KeyboardWAVRecorder.headerByteCount + 1000)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: finalData) == 1000)

        // Unaligned odd-offset Data slice (sharing parent buffer at startIndex == 1) computes RMS safely.
        var padded = Data([0xAA])
        for i in 0 ..< 400 {
            var sample = Int16(i.isMultiple(of: 2) ? 14_000 : -14_000).littleEndian
            withUnsafeBytes(of: &sample) { padded.append(contentsOf: $0) }
        }
        padded.append(0xBB)
        let oddSlice = padded[1 ..< padded.count]
        #expect(oddSlice.startIndex == 1)
        #expect(KeyboardWAVRecorder.normalizedLevel(forPCM16: oddSlice) > 0.5)
    }

    @Test
    @MainActor
    func `KeyboardSetupStatus relies on readable AppleKeyboards and only falls back to lastActiveDate when AppleKeyboards is nil or empty`() {
        let stdSuite = "fd-kb-setup-std-\(UUID().uuidString)"
        let grpSuite = "fd-kb-setup-grp-\(UUID().uuidString)"
        let stdDefaults = UserDefaults(suiteName: stdSuite)!
        let grpDefaults = UserDefaults(suiteName: grpSuite)!
        defer {
            stdDefaults.removePersistentDomain(forName: stdSuite)
            grpDefaults.removePersistentDomain(forName: grpSuite)
        }

        // Record prior active observation and Full Access in shared defaults.
        KeyboardPreferences.recordExtensionObservation(hasFullAccess: true, in: grpDefaults, notify: false)
        #expect(KeyboardPreferences.lastActiveDate(in: grpDefaults) != nil)

        // 1. Readable AppleKeyboards without our bundle ID -> isKeyboardAdded == false even if lastActiveDate != nil.
        stdDefaults.set(["en_US@sw=QWERTY;hw=Automatic"], forKey: "AppleKeyboards")
        let removedStatus = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(!removedStatus.isKeyboardAdded)
        #expect(!removedStatus.hasFullAccess)
        #expect(!removedStatus.isReady)

        // 2. Readable AppleKeyboards containing our bundle ID -> isKeyboardAdded == true.
        stdDefaults.set(
            ["en_US@sw=QWERTY;hw=Automatic", KeyboardPreferences.keyboardBundleIdentifier],
            forKey: "AppleKeyboards",
        )
        let addedStatus = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(addedStatus.isKeyboardAdded)
        #expect(addedStatus.hasFullAccess)
        #expect(addedStatus.isReady)

        // 3. Nil AppleKeyboards falls back to lastActiveDate != nil.
        stdDefaults.removeObject(forKey: "AppleKeyboards")
        let nilFallback = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(nilFallback.isKeyboardAdded)

        // 4. Empty AppleKeyboards also falls back to lastActiveDate != nil.
        stdDefaults.set([String](), forKey: "AppleKeyboards")
        let emptyFallback = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(emptyFallback.isKeyboardAdded)

        // When lastActiveDate is absent, nil/empty AppleKeyboards reports false.
        KeyboardPreferences.reset(in: grpDefaults)
        let noActiveFallback = KeyboardSetupStatus.current(
            standardDefaults: stdDefaults,
            sharedDefaults: grpDefaults,
            microphoneAuthorized: true,
        )
        #expect(!noActiveFallback.isKeyboardAdded)
    }

    @Test
    func `CAS rejects concurrent sign-out during proactive early-refresh window instead of returning signed-out credential`() async throws {
        let store = KeyboardMemoryCredentialStore()
        // Expires in +60 s: unexpired yet inside the proactive early-refresh window (rejectedAccess == nil).
        try store.save(
            makeSampleStoredCredential(
                provider: "anthropic",
                access: "early-access",
                refresh: "early-refresh",
                expiresAt: Date.now.addingTimeInterval(60),
            ),
            for: "acct-early-signout",
        )

        let manager = KeyboardCredentialManager(
            store: store,
            lockDirectory: nil,
            httpExecutor: { request in
                // User signs out in main app while proactive refresh HTTP call is in flight.
                store.removeCredential(for: "acct-early-signout")
                let json = """
                {"access_token":"ghost-access","refresh_token":"ghost-refresh","expires_in":3600}
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            },
            onStatePersisted: {},
        )

        var caught: KeyboardCredentialError?
        do {
            _ = try await manager.validCredential(
                for: "acct-early-signout",
                provider: .claude,
                region: nil,
                replacing: nil,
            )
        } catch let error as KeyboardCredentialError {
            caught = error
        }

        #expect(caught == .signInRequired)
        #expect(try store.credential(for: "acct-early-signout") == nil)
    }

    @Test
    func `System speech stays on the device whenever the recognizer can`() {
        #expect(SystemSpeechTranscriber.makeLegacyRequest(supportsOnDeviceRecognition: true).requiresOnDeviceRecognition)
        #expect(!SystemSpeechTranscriber.makeLegacyRequest(supportsOnDeviceRecognition: false).requiresOnDeviceRecognition)
    }

    @Test
    func `Keyboard settings row says what is left to do`() {
        func value(added: Bool, fullAccess: Bool, opened: Bool) -> String {
            SettingController.SettingContent.KeyboardSettingsController.keyboardValue(
                for: KeyboardSetupStatus(isMicrophoneAuthorized: true, isKeyboardAdded: added, hasFullAccess: fullAccess),
                hasBeenOpened: opened,
            )
        }
        #expect(value(added: false, fullAccess: false, opened: false) == String(localized: "Set Up"))
        #expect(value(added: true, fullAccess: false, opened: false) == String(localized: "Added"))
        #expect(value(added: true, fullAccess: false, opened: true) == String(localized: "Set Up"))
        #expect(value(added: true, fullAccess: true, opened: true) == String(localized: "Ready"))
    }

    /// `.partial` and `.end` are results before and at a pause, `.final` is the last one.
    private enum SpeechResult { case partial(String), end(String), final(String) }

    private func transcript(_ results: SpeechResult...) -> SpeechTranscriptUpdate {
        var transcript = LegacySpeechTranscript()
        for result in results {
            switch result {
            case let .partial(text): transcript.receive(text, endsSegment: false, isFinal: false)
            case let .end(text): transcript.receive(text, endsSegment: true, isFinal: false)
            case let .final(text): transcript.receive(text, endsSegment: false, isFinal: true)
            }
        }
        return transcript.update
    }

    @Test
    func `Words before a pause are kept`() {
        #expect(transcript(.partial("你"), .end("你好"), .partial("今天"), .final("今天天气不错")).fullText == "你好今天天气不错")
        #expect(transcript(.end("Hello"), .partial("how"), .final("how are you")).fullText == "Hello how are you")
        #expect(transcript(.end("今天用"), .final("FlowDown")).fullText == "今天用 FlowDown")
        #expect(transcript(.end("안녕하세요"), .final("반갑습니다")).fullText == "안녕하세요 반갑습니다")
        #expect(transcript(.end("one"), .end("two"), .end("three"), .final("four")).fullText == "one two three four")
        // Begins like the text before the pause.
        #expect(transcript(.end("The"), .partial("There"), .final("There it is")).fullText == "The There it is")
        #expect(transcript(.end("我们走"), .partial("我"), .partial("我们走"), .final("我们走吧")).fullText == "我们走我们走吧")
    }

    @Test
    func `The part before a pause is stable and the rest is not`() {
        #expect(transcript(.end("Hello"), .partial("how are")) == SpeechTranscriptUpdate(stableText: "Hello", volatileText: " how are"))
        #expect(transcript(.partial("Hello")) == SpeechTranscriptUpdate(stableText: "", volatileText: "Hello"))
        #expect(transcript(.end("Hello"), .final("how")) == SpeechTranscriptUpdate(stableText: "Hello how", volatileText: ""))
    }

    @Test
    func `Nothing is repeated when the recognizer repeats it`() {
        // The last result is the last segment again.
        #expect(transcript(.end("Hello"), .end("how are you"), .final("How are you?")).fullText == "Hello How are you?")
        #expect(transcript(.end("你好"), .final("你好。")).fullText == "你好。")
        // Every result is the whole text.
        #expect(transcript(.partial("Hello"), .partial("Hello how"), .final("Hello, how are you")).fullText == "Hello, how are you")
        #expect(transcript(.end("你好"), .partial("你好，今天"), .final("你好，今天天气不错")).fullText == "你好，今天天气不错")
        #expect(transcript(.end("Hello"), .partial("how"), .final("Hello how are you")).fullText == "Hello how are you")
    }

    @Test
    func `Another beginning is a new segment, a correction is not`() {
        #expect(transcript(.partial("今天天气不错"), .partial("我"), .final("我们出去走走")).fullText == "今天天气不错我们出去走走")
        #expect(transcript(.partial("see you tomorrow"), .partial("and"), .final("and bring lunch")).fullText == "see you tomorrow and bring lunch")
        #expect(transcript(.partial("I scream"), .final("Ice cream")).fullText == "Ice cream")
        #expect(transcript(.partial("two thousand twenty six"), .final("2026")).fullText == "2026")
        #expect(transcript(.partial("two thousand twenty six is"), .final("2026 is")).fullText == "2026 is")
    }

    @Test
    func `Ending without a last result keeps every segment`() {
        #expect(transcript(.end("Hello"), .partial("how are")).fullText == "Hello how are")
        #expect(transcript(.end("Hello"), .partial("how are"), .final("")).fullText == "Hello how are")
        #expect(transcript(.end("Hello"), .partial("")).fullText == "Hello")
        #expect(transcript().fullText.isEmpty)
    }
}
