@testable import FlowDown
import Foundation
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct KeyboardCoordinatorTests {
    /// What surrounds the keyboard.
    @MainActor
    private final class Surroundings {
        var hasFullAccess = true
        var accounts: [KeyboardSubscriptionAccount] = []
        var openedLinks: [String] = []
        var textModel: KeyboardTextModel?
    }

    /// A keyboard with a fake microphone and fake services.
    @MainActor
    private final class Keyboard {
        let surroundings = Surroundings()
        let proxy = MockKeyboardTextProxy()
        let microphone = MockKeyboardAudioCapture()
        let systemVoice = FakeKeyboardService()
        let service = FakeKeyboardService()
        let textActions = FakeKeyboardService()
        let view = FlowDownKeyboardView()
        let store: KeyboardRecoveryStore
        let defaults: UserDefaults
        let coordinator: FlowDownKeyboardCoordinator
        private let name = "fd-kb-coordinator-\(UUID().uuidString)"

        init(hasFullAccess: Bool = true) {
            surroundings.hasFullAccess = hasFullAccess
            store = KeyboardRecoveryStore(directoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
            defaults = UserDefaults(suiteName: name)!
            coordinator = FlowDownKeyboardCoordinator(
                keyboardView: view,
                audioCapture: microphone,
                transcriber: KeyboardRecordingTranscriber(systemVoice: systemVoice, service: service),
                textActionService: textActions,
                recoveryStore: store,
                accountsProvider: { [surroundings] in surroundings.accounts },
                textModelProvider: { [surroundings] in surroundings.textModel },
                sharedDefaults: defaults,
                textProxy: proxy,
                hasFullAccess: { [surroundings] in surroundings.hasFullAccess },
                needsInputModeSwitchKey: { false },
                openURL: { [surroundings] in surroundings.openedLinks.append($0.absoluteString) },
                advanceInputMode: {},
            )
            coordinator.attach()
        }

        func close() {
            coordinator.disappear()
            defaults.removePersistentDomain(forName: name)
            if let directory = store.directoryURL { try? FileManager.default.removeItem(at: directory) }
        }

        var state: KeyboardVisualState { coordinator.stateMachine.snapshot.state }
        var notice: KeyboardNotice? { coordinator.stateMachine.snapshot.notice }
        var hasRecording: Bool { store.recordingURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

        func tap() {
            view.callbacks.onPress()
            view.callbacks.onRelease(false)
        }

        /// Taps, speaks for a second and taps again.
        func speak() {
            tap()
            microphone.hear(seconds: 1)
            tap()
        }

        func reaches(_ state: KeyboardVisualState) async -> Bool {
            await waitUntil { self.state == state }
        }

        /// Signs in to a service, chooses it, and agrees to send `purposes` to it.
        func choose(_ provider: KeyboardSubscriptionProvider, agreeingTo purposes: Set<KeyboardPreferences.Purpose>) {
            let account = makeSampleAccount(id: "acct-\(provider.rawValue)", provider: provider)
            surroundings.accounts.append(account)
            if provider == .chatGPT { KeyboardPreferences.setTranscriptionAccountID(account.accountID, in: defaults) }
            for purpose in purposes { KeyboardPreferences.accept(provider.rawValue, for: purpose, in: defaults) }
        }

        /// Lets everything that is already on its way arrive.
        func settle() async {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - Speaking

    @Test
    func `A tap starts, another one finishes, and the words go in unchanged`() async throws {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let text = "um, meet at 3 PM , 明天下午三点。"
        let latch = AsyncLatch()
        keyboard.systemVoice.answers = [.success(text)]
        keyboard.systemVoice.latch = latch
        #expect(keyboard.state == .ready)

        keyboard.tap()
        #expect(keyboard.state == .recording)
        #expect(await waitUntil { keyboard.microphone.startCount == 1 })
        keyboard.microphone.hear(seconds: 2)
        #expect(await waitUntil { keyboard.coordinator.stateMachine.snapshot.caption == "0:02" })

        keyboard.tap()
        #expect(keyboard.state == .transcribing)
        #expect(await waitUntil { keyboard.systemVoice.recordings.count == 1 })
        #expect(keyboard.proxy.buffer.isEmpty)
        // The recording is still there while nothing is inserted.
        #expect(keyboard.hasRecording)

        latch.signal()
        #expect(await keyboard.reaches(.ready))
        #expect(keyboard.proxy.buffer == text)
        #expect(!keyboard.hasRecording)
        #expect(keyboard.coordinator.stateMachine.snapshot.showsTextActions)
        let recording = try #require(keyboard.systemVoice.recordings.first ?? nil)
        #expect(KeyboardWAVRecorder.readHeaderDataByteCount(from: recording) == 64000)
        #expect(recording.count == 64000 + KeyboardWAVRecorder.headerByteCount)
    }

    @Test
    func `Holding records until the finger is lifted`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.view.callbacks.onPress()
        keyboard.microphone.hear(seconds: 1)
        #expect(keyboard.state == .recording)
        keyboard.view.callbacks.onRelease(true)
        #expect(keyboard.state == .transcribing)
        #expect(await keyboard.reaches(.ready))
        #expect(keyboard.proxy.buffer == "Hello")
    }

    @Test
    func `A touch that recorded nothing is forgotten`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.view.callbacks.onPress()
        keyboard.microphone.hear(seconds: 0.1)
        keyboard.view.callbacks.onRelease(true)
        await keyboard.settle()
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)
        #expect(keyboard.systemVoice.recordings.isEmpty)
    }

    @Test
    func `A tap finishes the recording after the system took away the touch that started it`() {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        // The recognizer was cancelled, so nothing was released.
        keyboard.view.callbacks.onPress()
        keyboard.microphone.hear(seconds: 1)
        #expect(keyboard.state == .recording)
        keyboard.tap()
        #expect(keyboard.state == .transcribing)
    }

    @Test
    func `VoiceOver starts and finishes without a touch`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.view.callbacks.onActivate()
        #expect(keyboard.state == .recording)
        keyboard.microphone.hear(seconds: 1)
        keyboard.view.callbacks.onActivate()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
    }

    @Test
    func `Recording finishes by itself when it is full`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.success("Five minutes")]
        keyboard.tap()
        keyboard.microphone.hear(seconds: KeyboardWAVRecorder.maxDurationSeconds)
        #expect(await waitUntil { keyboard.proxy.buffer == "Five minutes" })
        #expect(keyboard.state == .ready)
    }

    @Test
    func `When nothing was heard the next tap records again`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.failure(.nothingHeard)]
        keyboard.speak()
        #expect(await waitUntil { keyboard.notice == .nothingHeard })
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)
        #expect(keyboard.proxy.buffer.isEmpty)
        keyboard.tap()
        #expect(keyboard.state == .recording)
        #expect(keyboard.notice == nil)
    }

    @Test
    func `Speaking before the microphone was ready is not ignored`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.view.callbacks.onPress()
        try? await Task.sleep(for: .seconds(FlowDownKeyboardView.holdDuration + 0.1))
        keyboard.view.callbacks.onRelease(true)
        #expect(keyboard.state == .ready)
        #expect(keyboard.notice == .nothingHeard)

        keyboard.view.callbacks.onPress()
        keyboard.view.callbacks.onRelease(false)
        keyboard.tap()
        #expect(keyboard.state == .ready)
        #expect(keyboard.notice == nil)
    }

    @Test
    func `Lifting the finger does nothing when the circle meanwhile says something else`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.latch = latch
        keyboard.systemVoice.answers = [.success("Hello"), .failure(.offline)]
        keyboard.speak()
        keyboard.view.callbacks.onPress()
        latch.signal()
        #expect(await keyboard.reaches(.ready))
        keyboard.view.callbacks.onRelease(true)
        #expect(keyboard.state == .ready)
        #expect(keyboard.microphone.startCount == 1)

        keyboard.systemVoice.latch = nil
        keyboard.speak()
        keyboard.view.callbacks.onPress()
        #expect(await keyboard.reaches(.retry(.offline)))
        keyboard.view.callbacks.onRelease(false)
        #expect(keyboard.state == .retry(.offline))
        #expect(keyboard.systemVoice.recordings.count == 2)
    }

    @Test
    func `Text waits for a tap when the person went to another text field`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.latch = latch
        keyboard.systemVoice.answers = [.success("A secret")]
        keyboard.speak()
        keyboard.proxy.documentIdentifier = UUID()
        keyboard.proxy.buffer = "Search"
        latch.signal()
        #expect(await keyboard.reaches(.transcript))
        #expect(keyboard.proxy.buffer == "Search")
        #expect(keyboard.hasRecording)

        // The text expires before the recording does.
        keyboard.store.saveTranscript("A secret", now: .now - KeyboardRecoveryStore.maxTranscriptAge - 1)
        keyboard.tap()
        #expect(keyboard.state == .unfinished)
        #expect(keyboard.hasRecording)
        #expect(keyboard.proxy.buffer == "Search")
        keyboard.systemVoice.answers = [.success("A secret")]
        keyboard.tap()
        keyboard.proxy.documentIdentifier = UUID()
        #expect(await keyboard.reaches(.transcript))

        keyboard.proxy.documentIdentifier = UUID()
        keyboard.proxy.buffer = ""
        keyboard.tap()
        #expect(keyboard.proxy.buffer == "A secret")
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)
        #expect(keyboard.store.loadPending() == nil)
    }

    // MARK: - A recording never gets lost

    @Test
    func `After a failure the next tap transcribes the same recording`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.failure(.offline), .failure(.timedOut), .success("Hello")]
        keyboard.speak()
        for failure in [KeyboardServiceFailure.offline, .timedOut] {
            #expect(await keyboard.reaches(.retry(failure)))
            #expect(keyboard.hasRecording)
            #expect(keyboard.proxy.buffer.isEmpty)
            keyboard.tap()
        }
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
        #expect(!keyboard.hasRecording)
        #expect(keyboard.systemVoice.recordings.count == 3)
        #expect(Set(keyboard.systemVoice.recordings).count == 1)
        #expect(keyboard.systemVoice.recordings.first != .some(nil))
    }

    @Test
    func `Cancel deletes the recording`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }

        keyboard.tap()
        keyboard.microphone.hear(seconds: 1)
        keyboard.view.callbacks.onCancel()
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)

        keyboard.systemVoice.answers = [.failure(.offline)]
        keyboard.speak()
        #expect(await keyboard.reaches(.retry(.offline)))
        keyboard.view.callbacks.onCancel()
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)
    }

    @Test
    func `A text that arrives after Cancel is dropped`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.latch = latch
        keyboard.systemVoice.answers = [.success("Too late")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.systemVoice.recordings.count == 1 })
        keyboard.view.callbacks.onCancel()
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)

        latch.signal()
        #expect(await waitUntil { keyboard.systemVoice.answeredCount == 1 })
        await keyboard.settle()
        #expect(keyboard.proxy.buffer.isEmpty)
        #expect(keyboard.state == .ready)
    }

    @Test
    func `A keyboard that disappears while recording continues the next time`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.tap()
        keyboard.microphone.hear(seconds: 1)
        keyboard.coordinator.disappear()
        #expect(keyboard.hasRecording)

        keyboard.coordinator.appear()
        #expect(keyboard.state == .unfinished)
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.tap()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
        #expect(!keyboard.hasRecording)
    }

    @Test
    func `A keyboard that disappears while transcribing drops the text and continues the next time`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.latch = latch
        keyboard.systemVoice.answers = [.success("Too late"), .success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.systemVoice.recordings.count == 1 })
        keyboard.coordinator.disappear()

        latch.signal()
        #expect(await waitUntil { keyboard.systemVoice.answeredCount == 1 })
        await keyboard.settle()
        #expect(keyboard.proxy.buffer.isEmpty)
        #expect(keyboard.hasRecording)

        keyboard.coordinator.appear()
        #expect(keyboard.state == .unfinished)
        keyboard.tap()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
    }

    @Test
    func `Appearing again does not touch a recording that is running`() {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.tap()
        keyboard.microphone.hear(seconds: 1)
        keyboard.coordinator.appear()
        #expect(keyboard.state == .recording)
        #expect(keyboard.hasRecording)
    }

    @Test
    func `An interruption keeps what was said until then`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.tap()
        keyboard.microphone.hear(seconds: 1)
        keyboard.microphone.onInterrupted?(.suspendedBySystem)
        #expect(keyboard.state == .unfinished)
        #expect(keyboard.hasRecording)

        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.tap()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
    }

    @Test
    func `An interruption after recording changes nothing`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.latch = latch
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.speak()
        keyboard.microphone.onInterrupted?(.suspendedBySystem)
        keyboard.microphone.onFailure?(.webContentTerminated)
        #expect(keyboard.state == .transcribing)
        latch.signal()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
    }

    // MARK: - Recording is not possible

    @Test(arguments: [
        KeyboardAudioCaptureFailure.insufficientMemory(availableBytes: 18_000_000, requiredBytes: 32_000_000),
        .lockdownOrUnavailable, .permissionDenied, .handshakeTimeout,
    ])
    func `Without a microphone a tap opens the recorder of FlowDown`(failure: KeyboardAudioCaptureFailure) async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.microphone.startResult = .failure(failure)
        keyboard.tap()
        #expect(await keyboard.reaches(.unavailable))
        #expect(keyboard.surroundings.openedLinks.isEmpty)
        keyboard.tap()
        #expect(keyboard.surroundings.openedLinks == ["flowdown://keyboard/record"])
        #expect(keyboard.microphone.startCount == 1)

        // The next time it tries again.
        keyboard.coordinator.disappear()
        keyboard.coordinator.appear()
        #expect(keyboard.state == .ready)
    }

    @Test
    func `A microphone that fails later keeps what was said until then`() {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.tap()
        keyboard.microphone.hear(seconds: 1)
        keyboard.microphone.onFailure?(.webContentTerminated)
        #expect(keyboard.state == .unfinished)
        #expect(keyboard.hasRecording)
    }

    @Test
    func `Text from the recorder of FlowDown goes in with a tap`() {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.store.saveTranscript("Recorded in FlowDown")
        keyboard.coordinator.appear()
        #expect(keyboard.state == .transcript)
        #expect(keyboard.proxy.buffer.isEmpty)
        keyboard.tap()
        #expect(keyboard.proxy.buffer == "Recorded in FlowDown")
        #expect(keyboard.state == .ready)
        #expect(keyboard.store.loadPending() == nil)
        #expect(keyboard.coordinator.stateMachine.snapshot.showsTextActions)
    }

    @Test
    func `Without Full Access a tap opens Settings`() async {
        let keyboard = Keyboard(hasFullAccess: false)
        defer { keyboard.close() }
        #expect(keyboard.state == .noFullAccess)
        keyboard.tap()
        #expect(keyboard.surroundings.openedLinks == [UIApplication.openSettingsURLString])
        await keyboard.settle()
        #expect(keyboard.microphone.startCount == 0)

        keyboard.view.callbacks.onSpace()
        #expect(keyboard.proxy.buffer == " ")
    }

    // MARK: - The chosen service

    @Test(arguments: [KeyboardServiceFailure.offline, .timedOut, .signInExpired, .usageLimit, .failed])
    func `Nobody takes over when the chosen service fails`(failure: KeyboardServiceFailure) async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.choose(.chatGPT, agreeingTo: [.speech])
        keyboard.service.answers = [.failure(failure)]
        keyboard.systemVoice.answers = [.success("Wrong")]
        keyboard.speak()
        #expect(await keyboard.reaches(.retry(failure)))
        await keyboard.settle()
        #expect(keyboard.service.accounts.map(\.provider) == [.chatGPT])
        #expect(keyboard.systemVoice.recordings.isEmpty)
        #expect(keyboard.proxy.buffer.isEmpty)
        #expect(keyboard.hasRecording)
    }

    @Test
    func `A chosen service without a sign-in asks for it and keeps the recording`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.choose(.chatGPT, agreeingTo: [.speech])
        keyboard.surroundings.accounts = []
        keyboard.speak()
        #expect(await keyboard.reaches(.retry(.signInExpired)))
        #expect(keyboard.systemVoice.recordings.isEmpty)
        #expect(keyboard.service.recordings.isEmpty)
        keyboard.tap()
        #expect(keyboard.surroundings.openedLinks == ["flowdown://settings/keyboard"])
        #expect(keyboard.hasRecording)
    }

    @Test
    func `Nothing leaves the device before the person agreed`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.choose(.chatGPT, agreeingTo: [])
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
        #expect(keyboard.service.recordings.isEmpty)
    }

    @Test
    func `Without a model the text stays and the keyboard asks to choose one`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.success("um hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "um hello" })
        keyboard.view.callbacks.onTextAction(.tidy)
        #expect(await waitUntil { keyboard.notice == .chooseModel })
        #expect(keyboard.state == .ready)
        #expect(keyboard.proxy.buffer == "um hello")
        #expect(keyboard.textActions.texts.isEmpty)
        keyboard.tap()
        #expect(keyboard.surroundings.openedLinks == ["flowdown://settings/keyboard"])
    }

    // MARK: - A language that is left out

    @Test
    func `A language that is left out is said once, after the text went in`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.leavesOutLanguage = true
        keyboard.systemVoice.leftOutLatch = latch
        keyboard.systemVoice.answers = [.success("Hello"), .success(" again")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.systemVoice.leftOutCount == 1 })
        // The text does not wait for the answer.
        #expect(keyboard.proxy.buffer == "Hello")
        #expect(keyboard.state == .ready)
        #expect(keyboard.notice == nil)
        #expect(!KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))

        latch.signal()
        #expect(await waitUntil { keyboard.notice == .speechNotAllowed })
        #expect(KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))
        #expect(keyboard.proxy.buffer == "Hello")
        #expect(keyboard.coordinator.stateMachine.snapshot.showsTextActions)

        // Holding records at once, and the hint is gone for good.
        keyboard.view.callbacks.onPress()
        #expect(keyboard.state == .recording)
        #expect(keyboard.notice == nil)
        keyboard.microphone.hear(seconds: 1)
        keyboard.view.callbacks.onRelease(true)
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello again" })
        await keyboard.settle()
        #expect(keyboard.notice == nil)
        #expect(keyboard.systemVoice.leftOutCount == 1)
        #expect(keyboard.surroundings.openedLinks.isEmpty)
    }

    @Test(arguments: [false, true])
    func `A tap on the hint opens the keyboard settings`(isVoiceOver: Bool) async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.leavesOutLanguage = true
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.notice == .speechNotAllowed })
        if isVoiceOver { keyboard.view.callbacks.onActivate() } else { keyboard.tap() }
        #expect(keyboard.surroundings.openedLinks == ["flowdown://settings/keyboard"])
        #expect(keyboard.state == .ready)
        #expect(!keyboard.hasRecording)
        #expect(keyboard.proxy.buffer == "Hello")
    }

    @Test
    func `The next recording does not wait for the hint, which comes after the next text`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.leavesOutLanguage = true
        keyboard.systemVoice.leftOutLatch = latch
        keyboard.systemVoice.answers = [.success("Hello"), .success(" again")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.systemVoice.leftOutCount == 1 })
        keyboard.tap()
        #expect(keyboard.state == .recording)
        latch.signal()
        await keyboard.settle()
        #expect(keyboard.state == .recording)
        #expect(keyboard.notice == nil)
        #expect(!KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))

        keyboard.microphone.hear(seconds: 1)
        keyboard.tap()
        #expect(await waitUntil { keyboard.notice == .speechNotAllowed })
        #expect(keyboard.proxy.buffer == "Hello again")
        #expect(KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))
    }

    @Test
    func `A keyboard that disappears before the hint says it another time`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        let latch = AsyncLatch()
        keyboard.systemVoice.leavesOutLanguage = true
        keyboard.systemVoice.leftOutLatch = latch
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.systemVoice.leftOutCount == 1 })
        keyboard.coordinator.disappear()
        latch.signal()
        await keyboard.settle()
        #expect(keyboard.notice == nil)
        #expect(!KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))
    }

    @Test
    func `Without a language that is left out there is no hint`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.systemVoice.leftOutCount == 1 })
        await keyboard.settle()
        #expect(keyboard.proxy.buffer == "Hello")
        #expect(keyboard.notice == nil)
        #expect(!KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))
    }

    @Test(arguments: [KeyboardServiceFailure.failed, .speechNotAllowed, .nothingHeard])
    func `A failed transcription has its own message instead of the hint`(failure: KeyboardServiceFailure) async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.leavesOutLanguage = true
        keyboard.systemVoice.answers = [.failure(failure)]
        keyboard.speak()
        #expect(await keyboard.reaches(failure == .nothingHeard ? .ready : .retry(failure)))
        await keyboard.settle()
        #expect(keyboard.notice == (failure == .nothingHeard ? .nothingHeard : nil))
        #expect(keyboard.systemVoice.leftOutCount == 0)
        #expect(!KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))
    }

    @Test
    func `Another service gives no hint about System Voice`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.choose(.chatGPT, agreeingTo: [.speech])
        keyboard.systemVoice.leavesOutLanguage = true
        keyboard.service.answers = [.success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
        await keyboard.settle()
        #expect(keyboard.notice == nil)
        #expect(keyboard.systemVoice.leftOutCount == 0)
        #expect(!KeyboardPreferences.hasShownSpeechHint(in: keyboard.defaults))
    }

    // MARK: - Tidy and Translate

    @Test
    func `Without a model for text actions a tap opens the keyboard settings`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.systemVoice.answers = [.success("Hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello" })
        keyboard.view.callbacks.onTextAction(.translate)
        #expect(await waitUntil { keyboard.notice == .chooseModel })
        #expect(keyboard.state == .ready)
        #expect(keyboard.proxy.buffer == "Hello")
        keyboard.tap()
        #expect(keyboard.surroundings.openedLinks == ["flowdown://settings/keyboard"])
        #expect(keyboard.state == .ready)
    }

    @Test
    func `Tidy replaces the spoken text and Undo brings it back`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.surroundings.textModel = .apple
        keyboard.proxy.buffer = "Hi! "
        keyboard.systemVoice.answers = [.success("um see you")]
        keyboard.textActions.answers = [.success("See you.")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "Hi! um see you" })
        await keyboard.settle()
        // Nothing is tidied before the person asks for it.
        #expect(keyboard.textActions.texts.isEmpty)

        keyboard.view.callbacks.onTextAction(.tidy)
        #expect(keyboard.state == .editing(.tidy))
        #expect(await keyboard.reaches(.ready))
        #expect(keyboard.textActions.texts == ["um see you"])
        #expect(keyboard.textActions.models == [.apple])
        #expect(keyboard.proxy.buffer == "Hi! See you.")
        keyboard.view.callbacks.onUndo()
        #expect(keyboard.proxy.buffer == "Hi! um see you")
    }

    @Test
    func `A failed text action leaves the text alone and offline a tap repeats it`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.surroundings.textModel = .apple
        keyboard.systemVoice.answers = [.success("um hello")]
        keyboard.textActions.answers = [.failure(.usageLimit), .failure(.offline), .success("Hello.")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "um hello" })

        keyboard.view.callbacks.onTextAction(.tidy)
        #expect(await waitUntil { keyboard.notice == .editFailed(.tidy, .usageLimit) })
        #expect(keyboard.proxy.buffer == "um hello")

        keyboard.view.callbacks.onTextAction(.translate)
        #expect(await waitUntil { keyboard.notice == .editFailed(.translate, .offline) })
        #expect(keyboard.proxy.buffer == "um hello")
        keyboard.tap()
        #expect(keyboard.state == .editing(.translate))
        #expect(await waitUntil { keyboard.proxy.buffer == "Hello." })
    }

    @Test
    func `An edit that arrives after the keyboard disappeared is dropped`() async {
        let keyboard = Keyboard()
        defer { keyboard.close() }
        keyboard.surroundings.textModel = .apple
        keyboard.systemVoice.answers = [.success("um hello")]
        keyboard.speak()
        #expect(await waitUntil { keyboard.proxy.buffer == "um hello" })

        let latch = AsyncLatch()
        keyboard.textActions.latch = latch
        keyboard.textActions.answers = [.success("Too late")]
        keyboard.view.callbacks.onTextAction(.tidy)
        #expect(await waitUntil { keyboard.textActions.texts.count == 1 })
        keyboard.coordinator.disappear()
        latch.signal()
        #expect(await waitUntil { keyboard.textActions.answeredCount == 1 })
        await keyboard.settle()
        #expect(keyboard.proxy.buffer == "um hello")
        #expect(keyboard.state == .ready)
    }
}
