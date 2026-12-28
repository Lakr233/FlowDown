import Combine
@testable import FlowDown
import Foundation
import KWWKAI
import os
@testable import Storage
import Testing
import UIKit

/// The keyboard with the sign-in of ChatGPT that Codex and `kwwk` have: Speech to Text, Tidy and Translate, and renewing it
/// beside the app.
@Suite(.serialized, .globalAppState)
struct KeyboardChatGPTTranscriptionTests {
    private static let account = KeyboardSubscriptionAccount(
        accountID: "ACCOUNT-1", provider: .chatGPT, displayName: "ChatGPT", accountLabel: "a+b@example.com", region: nil,
        models: [.init(identifier: "gpt-6.1-sol", name: "GPT-6.1 Sol", capabilities: [.visual, .tool, .developerRole], contextLength: nil)],
    )

    private struct Upload {
        let request: URLRequest
        let body: Data
    }

    private enum Answer {
        case reply(Int, String, [String: String] = [:])
        case failure(URLError.Code)
        case hang
    }

    /// The Keychain items of the app as the keyboard reads and writes them.
    private final class SharedStore: KeyboardCredentialStoring {
        let app = SubscriptionCredentialMemoryStore()

        func credential(for accountID: String) throws -> KeyboardStoredCredential? {
            try app.credential(for: accountID.lowercased()).map { try JSONDecoder().decode(KeyboardStoredCredential.self, from: JSONEncoder().encode($0)) }
        }

        func save(_ credential: KeyboardStoredCredential, for accountID: String) throws {
            try app.save(JSONDecoder().decode(SubscriptionCredential.self, from: JSONEncoder().encode(credential)), for: accountID.lowercased())
        }

        func hostID() throws -> String? { try app.hostID() }
    }

    /// The app and the keyboard of one device, and ChatGPT.
    private final class Desk: Sendable {
        let openAI = ChatGPTTestServer()
        let store = SharedStore()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keyboard-chatgpt-\(UUID().uuidString)", isDirectory: true)
        let uploads = OSAllocatedUnfairLock<[Upload]>(uncheckedState: [])
        private let answers: OSAllocatedUnfairLock<[Answer]>

        init(_ answers: [Answer] = [], _ credential: (ChatGPTTestServer) -> SubscriptionCredential = { $0.codexCredential() }) throws {
            self.answers = .init(uncheckedState: answers)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try store.app.save(credential(openAI), for: "account-1")
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var manager: KeyboardCredentialManager {
            KeyboardCredentialManager(store: store, lockDirectory: directory, httpExecutor: { [openAI] request in
                let (response, body) = try await openAI.kwwkClient.request(
                    url: request.url!, method: request.httpMethod ?? "GET", headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody,
                )
                return (body, response)
            }, onStatePersisted: {})
        }

        /// A recording of so many seconds, and what the keyboard makes of it.
        func transcribe(seconds: Double = 2, timeout: TimeInterval = 20, account: KeyboardSubscriptionAccount = KeyboardChatGPTTranscriptionTests.account) async throws -> Result<String, KeyboardServiceFailure> {
            let recording = directory.appendingPathComponent("recording.wav"), samples = Data(repeating: 7, count: Int(seconds * 16000) * 2)
            try (KeyboardWAVRecorder.makeHeader(dataByteCount: UInt32(samples.count)) + samples).write(to: recording)
            let service = KeyboardTranscriptionService(credentialManager: manager, timeoutSeconds: timeout, temporaryDirectory: directory) { [uploads, answers] request, file in
                let body = try Data(contentsOf: file)
                uploads.withLockUnchecked { $0.append(Upload(request: request, body: body)) }
                switch answers.withLockUnchecked({ $0.isEmpty ? Answer.reply(200, #"{"text":"Hello."}"#) : $0.removeFirst() }) {
                case let .reply(status, body, headers):
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
                case let .failure(code): throw URLError(code)
                case .hang:
                    try await Task.sleep(for: .seconds(600))
                    throw URLError(.timedOut)
                }
            }
            let result = await service.transcribe(recording, using: account)
            #expect(FileManager.default.fileExists(atPath: recording.path), "the recording is kept for another try")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("transcription-") }.isEmpty)
            return result
        }

        func access() throws -> String { try #require(try store.credential(for: "account-1")?.tokens?.access) }
        var renewals: Int { openAI.read { $0.tokenRequests.count } }
    }

    // MARK: Speech to Text

    @Test
    func `a recording goes to ChatGPT in one field, aligned with Codex`() async throws {
        let desk = try Desk([.reply(200, #"{"text":"Hello, 世界."}"#)])
        #expect(try await desk.transcribe() == .success("Hello, 世界."))
        let upload = try #require(desk.uploads.withLockUnchecked { $0 }.first), headers = upload.request.allHTTPHeaderFields ?? [:], token = try desk.access()
        #expect(upload.request.url?.absoluteString == "https://chatgpt.com/backend-api/transcribe" && upload.request.httpMethod == "POST")
        #expect(headers["Authorization"] == "Bearer \(token)" && headers["chatgpt-account-id"] == "workspace-1", "\(headers.keys)")
        #expect(headers["User-Agent"] == "codex_cli_rs" && headers["originator"] == "codex_cli_rs")

        let boundary = try #require(headers["Content-Type"]?.components(separatedBy: "multipart/form-data; boundary=").last)
        let head = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        let tail = Data("\r\n--\(boundary)--\r\n".utf8)
        #expect(upload.body.starts(with: head) && upload.body.suffix(tail.count) == tail, "one part and nothing else")
        let recording = upload.body.dropFirst(head.count).dropLast(tail.count)
        #expect(recording.starts(with: Data("RIFF".utf8)) && recording.count == 44 + 2 * 32000)
        #expect(desk.renewals == 0)
    }

    @Test
    func `a recording under a second is filled with silence`() async throws {
        let desk = try Desk()
        #expect(try await desk.transcribe(seconds: 0.4) == .success("Hello."))
        let body = try #require(desk.uploads.withLockUnchecked { $0 }.first?.body)
        let wav = try #require(body.range(of: Data("RIFF".utf8))).lowerBound
        let samples = body[(wav + 44)...].prefix(32000)
        #expect(samples.prefix(12800).allSatisfy { $0 == 7 } && samples.count == 32000 && samples.dropFirst(12800).allSatisfy { $0 == 0 })
    }

    @Test
    func `only the ends of a transcript are trimmed`() {
        #expect(KeyboardTranscriptionService.heard(" \num,  so \"3 PM\" , 世界。\nBye .\n") == .success("um,  so \"3 PM\" , 世界。\nBye ."))
    }

    private static let failures: [([Answer], KeyboardServiceFailure, Int)] = [
        ([.reply(200, #"{"text":""}"#)], .nothingHeard, 1),
        ([.reply(200, #"{"text":" 。"}"#)], .nothingHeard, 1),
        ([.reply(200, #"{"error":{"code":402,"message":"Insufficient credits"}}"#)], .usageLimit, 1),
        ([.reply(200, "<html></html>")], .failed, 1),
        ([.reply(401, ""), .reply(401, "")], .signInExpired, 2),
        ([.reply(403, #"{"detail":"No."}"#)], .refused, 1),
        ([.reply(403, "<html></html>", ["cf-mitigated": "challenge"])], .refused, 1),
        ([.reply(200, "<html></html>", ["cf-mitigated": "challenge"])], .refused, 1),
        ([.reply(503, "<html></html>", ["Cf-Mitigated": "challenge"])], .refused, 1),
        ([.reply(429, "")], .usageLimit, 1),
        ([.reply(500, "")], .failed, 1),
        ([.failure(.notConnectedToInternet)], .offline, 1),
        ([.failure(.timedOut)], .timedOut, 1),
    ]

    @Test(arguments: failures.indices)
    func `what goes wrong is told apart, and nothing is asked again but after a 401`(_ index: Int) async throws {
        let (answers, failure, uploads) = Self.failures[index], desk = try Desk(answers)
        #expect(try await desk.transcribe() == .failure(failure))
        #expect(desk.uploads.withLockUnchecked { $0.count } == uploads && desk.renewals == uploads - 1)
        #expect(try desk.store.credential(for: "account-1")?.tokens != nil)
    }

    @Test
    func `a recording ChatGPT does not answer ends with the time there is`() async throws {
        let desk = try Desk([.hang])
        #expect(try await desk.transcribe(timeout: 0.5) == .failure(.timedOut))
    }

    @Test
    func `a refused token is renewed once and the recording sent again`() async throws {
        let desk = try Desk([.reply(401, "")]), old = try desk.access()
        #expect(try await desk.transcribe() == .success("Hello."))
        let sent = desk.uploads.withLockUnchecked { $0 }, new = try desk.access()
        #expect(sent.map { $0.request.value(forHTTPHeaderField: "Authorization") } == ["Bearer \(old)", "Bearer \(new)"])
        #expect(sent.count == 2 && sent[0].body.count == sent[1].body.count && old != new)
        let (form, headers) = desk.openAI.read { ($0.tokenRequests.last ?? [:], $0.tokenHeaders.last ?? [:]) }
        #expect(form["client_id"] == "app_EMoamEEZ73f0CkXaXp7hrann" && form["grant_type"] == "refresh_token")
        #expect(headers["User-Agent"] == "codex_cli_rs" && headers["originator"] == "codex_cli_rs", "\(headers)")
    }

    /// It cannot be used for this, and nothing is sent with it.
    @Test
    func `a former sign-in asks for a new one`() async throws {
        let desk = try Desk { $0.formerCredential() }
        var former = Self.account
        #expect(try await desk.transcribe(account: former) == .failure(.signInExpired))
        former.isFormerChatGPTSignIn = true
        #expect(try await desk.transcribe(account: former) == .failure(.signInExpired))
        #expect(desk.uploads.withLockUnchecked { $0.isEmpty })
    }

    @Test
    func `only a new sign-in is what a choice for ChatGPT uses`() throws {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("KeyboardChatGPT")
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(KeyboardServiceSelection.transcription(among: [Self.account], in: defaults) == .systemVoice)
        KeyboardPreferences.setTranscriptionAccountID(Self.account.accountID, in: defaults)
        KeyboardPreferences.accept(.chatGPT, for: .speech, in: defaults)
        #expect(KeyboardServiceSelection.transcription(among: [Self.account], in: defaults) == .account(Self.account))
        var former = Self.account
        former.isFormerChatGPTSignIn = true
        #expect(KeyboardServiceSelection.transcription(among: [former], in: defaults) == .signedOut)
        #expect(KeyboardServiceSelection.transcription(among: [], in: defaults) == .signedOut)
        // Chosen when OpenRouter was offered as well.
        let openRouter = makeSampleAccount(id: "acct-openrouter", provider: .openRouter)
        KeyboardPreferences.setTranscriptionAccountID(openRouter.accountID, in: defaults)
        #expect(KeyboardServiceSelection.transcription(among: [openRouter], in: defaults) == .systemVoice)
    }

    // MARK: Tidy and Translate

    @Test(arguments: [true, false])
    func `text goes the way the sign-in was made`(isFormer: Bool) async throws {
        let desk = try Desk { isFormer ? $0.formerCredential() : $0.codexCredential() }
        let sent = OSAllocatedUnfairLock<[URLRequest]>(uncheckedState: [])
        let service = KeyboardTextActionService(credentialManager: desk.manager, timeoutSeconds: 20) { request in
            sent.withLockUnchecked { $0.append(request) }
            let isFirst = sent.withLockUnchecked { $0.count } == 1
            let events = SubscriptionEvents.text("Tidied.").joined()
            return (Data((isFirst ? "" : events).utf8), HTTPURLResponse(url: request.url!, statusCode: isFirst ? 401 : 200, httpVersion: nil, headerFields: nil)!)
        }
        var account = Self.account
        account.isFormerChatGPTSignIn = isFormer
        #expect(await service.edit("tidied", instructions: "Tidy.", account: account) == .success("Tidied."))
        let requests = sent.withLockUnchecked { $0 }
        try #require(requests.count == 2 && desk.renewals == 1)
        let token = try desk.access()
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        let body = try #require(try JSONSerialization.jsonObject(with: requests[1].httpBody ?? Data()) as? [String: Any])
        #expect(body["store"] as? Bool == false && body["max_output_tokens"] == nil && body["instructions"] is String)
        #expect(requests[1].url?.absoluteString == (isFormer ? "https://api.openai.com/v1/responses" : "https://chatgpt.com/backend-api/codex/responses"))
        #expect(requests[1].value(forHTTPHeaderField: "chatgpt-account-id") == (isFormer ? nil : "workspace-1"))
        #expect(requests[1].value(forHTTPHeaderField: "User-Agent") == (isFormer ? nil : "codex_cli_rs"))
        #expect(requests[1].value(forHTTPHeaderField: "originator") == (isFormer ? nil : "codex_cli_rs"))
        #expect((requests[1].value(forHTTPHeaderField: "openai-beta") != nil) == !isFormer)
        #expect(desk.openAI.read { $0.tokenRequests.first?["client_id"] } == (isFormer ? "oaiapp_1" : "app_EMoamEEZ73f0CkXaXp7hrann"))
    }

    @Test(arguments: [
        (["gpt-6.1-sol", "gpt-5.4-nano", "gpt-5.6-luna", "gpt-6-luna"], "gpt-6-luna", "gpt-5.4-nano"),
        (["gpt-6.1-sol", "gpt-7-mini", "GPT-5.6-Luna"], "GPT-5.6-Luna", "gpt-7-mini"),
        (["gpt-6.1-sol", "gpt-5.4-mini"], "gpt-6-luna", "gpt-5.4-mini"),
        (["gpt-6.1-sol", "gpt-5.6-luna", "gpt-6-luna"], "gpt-6-luna", "gpt-6-luna"),
        (["gpt-6.1-sol", "gpt-5.4"], "gpt-6-luna", "gpt-6.1-sol"),
        ([], "gpt-6-luna", "gpt-5-mini"),
    ])
    func `the new sign-in uses Luna, and a former one the smallest model it has`(models: [String], new: String, former: String) {
        let account = makeSampleAccount(provider: .chatGPT, models: SubscriptionAccountSourceTests.models(models))
        #expect(KeyboardModelRouter.selectPlan(for: account, hasKWWKCredentials: true).modelIdentifier == new)
        #expect(KeyboardModelRouter.selectPlan(for: account, hasKWWKCredentials: false).modelIdentifier == former)
    }

    private static let modelRefusals = [
        (404, ""),
        (400, SubscriptionEvents.errorBody(code: "x", message: "No.", param: "model")),
        (403, SubscriptionEvents.errorBody(code: "model_not_allowed")),
        (200, SubscriptionEvents.failed(code: "model_not_found", after: "Half").joined()),
    ]

    /// As in the app: only a new sign-in gets the models another device put into the list. Not taken for a 401, which would
    /// renew the sign-in and ask again.
    @Test(arguments: modelRefusals.indices, [true, false])
    func `a model a former sign-in may not use asks for a new one`(_ index: Int, isFormer: Bool) async throws {
        let desk = try Desk { isFormer ? $0.formerCredential() : $0.codexCredential() }
        let before = try desk.access(), (status, body) = Self.modelRefusals[index], requests = OSAllocatedUnfairLock(initialState: 0)
        let service = KeyboardTextActionService(credentialManager: desk.manager, timeoutSeconds: 20) { request in
            requests.withLock { $0 += 1 }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        var account = Self.account
        account.isFormerChatGPTSignIn = isFormer
        #expect(await service.edit("tidied", instructions: "Tidy.", account: account) == .failure(isFormer ? .signInExpired : .failed))
        #expect(try requests.withLock { $0 } == 1 && desk.renewals == 0 && desk.access() == before)
    }

    // MARK: Beside the App

    /// The app ends the sign-in then. The keyboard only says so: the 401 may come from something in front of ChatGPT.
    @Test(arguments: ["", "<html></html>", #"{"error":"somebody_new"}"#, #"{"error":{"code":"refresh_token_expired"}}"#])
    func `a renewal answered with 401 is a sign-in that is over, and its tokens stay`(body: String) async throws {
        let desk = try Desk { $0.codexCredential(expiresIn: -1) }, before = try desk.store.app.credential(for: "account-1")
        desk.openAI.update { $0.tokenTrouble = [.body(status: 401, body)] }
        #expect(try await desk.transcribe() == .failure(.signInExpired))
        #expect(try desk.store.app.credential(for: "account-1") == before && desk.uploads.withLockUnchecked { $0.isEmpty })
        #expect(try await desk.transcribe() == .success("Hello."))
    }

    @Test
    func `the answer to a renewal is not written down`() async throws {
        let log = SubscriptionSignInTests.followLog(), secret = "keyboard-renewal-secret"
        for (status, failure) in [(200, KeyboardServiceFailure.failed), (400, .failed), (401, .signInExpired), (429, .failed), (500, .failed)] {
            let desk = try Desk { $0.codexCredential(expiresIn: -1) }
            desk.openAI.update { $0.tokenTrouble = [.body(status: status, #"{"access_token":["\#(secret)"],"error":"\#(secret)"}"#)] }
            #expect(try await desk.transcribe() == .failure(failure), "\(status)")
        }
        #expect(try !log().contains(secret))
    }

    /// Each renewal uses up the token before it, so both must not renew with the same one.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func `the app and the keyboard renew at once and the sign-in stays`(isFormer: Bool) async throws {
        let desk = try Desk { isFormer ? $0.formerCredential(expiresIn: -1) : $0.codexCredential(expiresIn: -1) }
        let openAI = desk.openAI
        openAI.update { $0.tokenDelay = 0.2 }
        let sessions = SubscriptionSessions(
            store: desk.store.app, client: openAI.client, kwwkHTTPClient: openAI.kwwkClient, kwwkRefreshHTTPClient: openAI.kwwkClient,
            lockDirectory: desk.directory, observeDarwinNotifications: false,
        )
        async let app = sessions.accessToken(for: "ACCOUNT-1")
        async let keyboard = desk.manager.validCredential(for: "ACCOUNT-1", provider: .chatGPT, region: nil)
        let tokens = try await (app, keyboard.tokens?.access)
        #expect(tokens.0 == tokens.1 && desk.renewals == 1)
        #expect(try desk.store.app.credential(for: "account-1")?.isFormerChatGPTSignIn == isFormer)

        // Each reads what the other one saved.
        openAI.update { $0.tokenDelay = 0 }
        let next = try await desk.manager.validCredential(for: "ACCOUNT-1", provider: .chatGPT, region: nil, replacing: tokens.0)
        #expect(try await sessions.accessToken(for: "ACCOUNT-1", replacing: tokens.0) == next.tokens?.access)
        #expect(desk.renewals == 2)
        let last = try await sessions.accessToken(for: "ACCOUNT-1", replacing: next.tokens!.access)
        #expect(try desk.access() == last)
        #expect(desk.renewals == 3 && sessions.state(for: "ACCOUNT-1") == .signedIn)
        guard !isFormer else { return }
        #expect(try await sessions.kwwkCredentials(for: "ACCOUNT-1", provider: .chatGPT).extras["accountId"] == .string("workspace-1"))
    }

    @Test
    func `the app and the keyboard write the same record`() async throws {
        let desk = try Desk()
        let written = try desk.store.app.credential(for: "account-1")
        let read = try #require(try desk.store.credential(for: "account-1"))
        #expect(!read.isFormerChatGPTSignIn && read.kwwkStoreID == "openai-codex" && read.kwwkCredentials?.extras["accountId"] == .string("workspace-1"))
        try desk.store.save(read, for: "account-1")
        #expect(try desk.store.app.credential(for: "account-1") == written)

        let renewed = try await desk.manager.validCredential(for: "ACCOUNT-1", provider: .chatGPT, region: nil, replacing: read.tokens!.access)
        #expect(renewed.kwwkStoreID == "openai-codex" && renewed.subject == read.subject && renewed.clientID == read.clientID)
        #expect(renewed.kwwkCredentials?.access == renewed.tokens?.access && renewed.kwwkCredentials?.extras == read.kwwkCredentials?.extras)
    }

    // MARK: Settings

    @MainActor
    private static func rows(_ menu: [UIMenuElement]) -> [UIAction] {
        menu.flatMap { element in (element as? UIMenu).map { rows($0.children) } ?? [element as? UIAction].compactMap(\.self) }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func `ChatGPT comes after System Voice, also for somebody who is not signed in`() async throws {
        let chosen = KeyboardPreferences.transcriptionAccountID()
        KeyboardPreferences.setTranscriptionAccountID(nil)
        defer { KeyboardPreferences.setTranscriptionAccountID(chosen) }
        try await SyncedDevice.with("speech-menu") { device in
            let area = try await device.launch(), controller = SettingController.SettingContent.KeyboardSettingsController()
            let empty = Self.rows(controller.speechMenu())
            #expect(empty.map(\.title) == [String(localized: "System Voice"), "ChatGPT"], "\(empty.map(\.title))")
            #expect(empty.map(\.state) == [.on, .off] && empty[1].subtitle == nil)

            var files = [
                SubscriptionAccounts.file(provider: "google-ai-ultra", creationMs: 1000), SubscriptionAccounts.file(provider: "openrouter", creationMs: 2000),
                SubscriptionAccounts.file(provider: "anthropic", creationMs: 3000), SubscriptionAccounts.file(email: "a+b@example.com", creationMs: 4000),
            ]
            for index in files.indices { files[index].account.subject = "subject-\(index)" }
            try await ConvTest.runOffMain { [files] in for file in files { try SmallFileStore.save(file, in: area) } }
            await SmallFilesCoordinator.shared.reloadNow()
            let sessions = SubscriptionSessions.shared
            for (file, provider) in zip(files, [SubscriptionProvider.googleAIUltra, .openRouter, .claude]) {
                try sessions.adopt(.permanentToken("token", provider: provider, subject: "s"), for: file.objectId)
            }
            let all = Self.rows(controller.speechMenu())
            for file in files { _ = await sessions.signOut(file.objectId) }
            #expect(all.map(\.title) == [String(localized: "System Voice"), "ChatGPT"], "\(all.map(\.title))")
        }
    }

    enum ChosenSignIn: CaseIterable {
        case good, former, expired
        /// ChatGPT takes it no longer, which only the keyboard has seen.
        case refused
    }

    @Test(.timeLimit(.minutes(1)), arguments: ChosenSignIn.allCases) @MainActor
    func `a tap on ChatGPT opens the sign-in unless there is a good one`(_ signIn: ChosenSignIn) async throws {
        let defaults = AppGroup.sharedDefaults, before = KeyboardPreferences.allKeys.map { ($0, defaults?.object(forKey: $0)) }
        defer { for (key, value) in before { defaults?.set(value, forKey: key) } }
        try await SubscriptionAccountSourceTests.with("speech-sign-in") { desk in
            let shared = SubscriptionAccountSource.shared
            SubscriptionAccountSource.shared = desk.source
            defer { SubscriptionAccountSource.shared = shared }
            let id = signIn == .former ? try await desk.formerAccount() : try await desk.signIn().accountID
            KeyboardPreferences.accept(.chatGPT, for: .speech)
            KeyboardPreferences.setTranscriptionAccountID(id)
            let token = try await desk.sessions.accessToken(for: id)
            if signIn == .expired || signIn == .refused { desk.server.update { $0.tokenTrouble = [.body(status: 401, "")] } }
            if signIn == .expired { _ = try? await desk.sessions.accessToken(for: id, replacing: token) }
            let pages = desk.browser.pages.count, renewals = desk.server.read { $0.tokenRequests.count }

            let controller = SettingController.SettingContent.KeyboardSettingsController()
            controller.sessions = desk.sessions
            try await withAsyncWindow(root: controller) { _, _ in
                let row = Self.rows(controller.speechMenu())[1]
                #expect(row.title == "ChatGPT" && (row.state == .on) == (signIn == .good || signIn == .refused))
                row.performWithSender(nil, target: nil)
                if signIn == .good {
                    await desk.expectSoon("it was asked") { desk.server.read { $0.tokenRequests.count } == renewals + 1 }
                    try await Task.sleep(for: .milliseconds(300))
                    #expect(desk.browser.pages.count == pages)
                } else {
                    await desk.expectSoon("the page") { desk.browser.pages.count == pages + 1 }
                    await desk.expectSoon("signed in") { Self.rows(controller.speechMenu())[1].state == .on && desk.sessions.state(for: id) == .signedIn }
                }
                #expect(desk.source.accounts.value.map(\.id) == [id] && !desk.sessions.isFormerChatGPTSignIn(for: id))
                #expect(KeyboardPreferences.transcriptionAccountID() == id && Self.rows(controller.speechMenu()).count == 2)
            }
        }
    }

    /// The caption has two lines in the narrowest keyboard.
    @Test(arguments: ["en", "de", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant"])
    func `the words for a refusal fit`(language: String) throws {
        let key = "ChatGPT refused the request. Switch to System Voice in Settings."
        let bundle = try #require(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
        let text = bundle.localizedString(forKey: key, value: "missing", table: nil)
        #expect(text != "missing" && (language == "en") == (text == key))
        let font = UIFont.systemFont(ofSize: 13)
        let size = (text as NSString).boundingRect(with: CGSize(width: 375 - 32, height: 1000), options: .usesLineFragmentOrigin, attributes: [.font: font], context: nil)
        #expect(size.height <= font.lineHeight * 2 + 4, "\(language): \(size.height)")
    }
}
