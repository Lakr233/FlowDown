@testable import FlowDown
import Foundation
import Testing

@Suite(.serialized)
@MainActor
struct KeyboardStateMachineTests {
    private let machine = KeyboardStateMachine()
    private let proxy = MockKeyboardTextProxy()

    /// Tidy or Translate from the tap to the answer.
    private func edit(into text: String) {
        #expect(machine.beginEditing(.tidy, using: proxy) != nil)
        machine.finishEditing(with: text, using: proxy)
    }

    // MARK: - Speaking

    @Test(arguments: [
        "um so we meet at 3 PM , no , 4 PM",
        "明天下午三点，用 FlowDown 开会。",
        "first line\nsecond line 👨‍👩‍👧 🇨🇳",
    ])
    func `What was heard goes in unchanged`(text: String) {
        machine.insertSpoken(text, using: proxy)
        #expect(proxy.buffer == text)
        #expect(machine.spokenText.versions == [text])
        #expect(machine.snapshot.canEdit)
        #expect(!machine.snapshot.canUndo)
    }

    @Test(arguments: [
        ("Hello.", "How are you?", "Hello. How are you?"),
        ("one", "2", "one 2"),
        ("안녕하세요", "반갑습니다", "안녕하세요 반갑습니다"),
        ("你好。", "今天天气不错。", "你好。今天天气不错。"),
        ("今天用", "FlowDown", "今天用FlowDown"),
        ("FlowDown", "很好用", "FlowDown很好用"),
        ("Hello ", "there", "Hello there"),
        ("Hello\n", "there", "Hello\nthere"),
        ("(", "there", "(there"),
        ("", "there", "there"),
    ])
    func `Only languages with spaces get one between two texts`(before: String, spoken: String, result: String) {
        proxy.buffer = before
        machine.insertSpoken(spoken, using: proxy)
        #expect(proxy.buffer == result)
    }

    @Test
    func `Texts spoken in a row are one text until a key is pressed`() {
        proxy.buffer = "Hi Ann,"
        machine.insertSpoken("see you", using: proxy)
        machine.insertSpoken("tomorrow.", using: proxy)
        #expect(proxy.buffer == "Hi Ann, see you tomorrow.")
        #expect(machine.spokenText.current == " see you tomorrow.")

        machine.insertKey("\n", using: proxy)
        #expect(!machine.snapshot.canEdit)
        #expect(machine.beginEditing(.tidy, using: proxy) == nil)

        machine.insertSpoken("Best, Tom", using: proxy)
        #expect(machine.beginEditing(.tidy, using: proxy) == "Best, Tom")
    }

    @Test
    func `Delete also ends the spoken text`() {
        machine.insertSpoken("Hello there", using: proxy)
        machine.deleteKey(using: proxy)
        #expect(proxy.buffer == "Hello ther")
        #expect(!machine.snapshot.canEdit)
    }

    @Test
    func `Moving the cursor away hides the text actions, coming back shows them`() {
        machine.insertSpoken("Hello there", using: proxy)
        proxy.buffer = "Hello"
        machine.syncDocument(proxy)
        #expect(!machine.snapshot.canEdit)
        proxy.buffer = "Hello there"
        machine.syncDocument(proxy)
        #expect(machine.snapshot.canEdit)
    }

    // MARK: - Undo

    @Test
    func `Undo goes back step by step to what was said`() {
        proxy.buffer = "Hi! "
        machine.insertSpoken("um see you tomorrow 👨‍👩‍👧", using: proxy)
        edit(into: "See you tomorrow.")
        edit(into: "Bis morgen.")
        #expect(proxy.buffer == "Hi! Bis morgen.")
        #expect(machine.snapshot.showsUndo)

        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hi! See you tomorrow.")
        #expect(machine.snapshot.showsUndo)
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hi! um see you tomorrow 👨‍👩‍👧")
        #expect(!machine.snapshot.showsUndo)
        #expect(machine.snapshot.showsTextActions)
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hi! um see you tomorrow 👨‍👩‍👧")
    }

    @Test
    func `Undo keeps what was said after the edit`() {
        machine.insertSpoken("um hello", using: proxy)
        edit(into: "Hello.")
        machine.insertSpoken("How are you?", using: proxy)
        #expect(proxy.buffer == "Hello. How are you?")
        machine.undo(using: proxy)
        #expect(proxy.buffer == "um hello How are you?")
    }

    @Test
    func `Undo is over once something was typed`() {
        machine.insertSpoken("um hello", using: proxy)
        edit(into: "Hello.")
        machine.insertKey(" ", using: proxy)
        #expect(!machine.snapshot.showsUndo)
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hello. ")
    }

    // MARK: - Replacing

    @Test
    func `A long text is replaced when the app shows only its end`() {
        let spoken = "This is a long text that somebody said without a break, so that the app hands out only the last part of it."
        proxy.contextLimit = 50
        proxy.buffer = "Before. "
        machine.insertSpoken(spoken, using: proxy)
        #expect(machine.snapshot.canEdit)
        #expect(machine.beginEditing(.tidy, using: proxy) == spoken)
        machine.finishEditing(with: "Short.", using: proxy)
        #expect(proxy.buffer == "Before. Short.")
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Before. " + spoken)
    }

    @Test(arguments: [50, 5, Int.max])
    func `Nothing is replaced when something else stands before the cursor`(contextLimit: Int) {
        machine.insertSpoken("This is a long text that somebody said without a break, and then went on.", using: proxy)
        #expect(machine.beginEditing(.translate, using: proxy) != nil)
        proxy.contextLimit = contextLimit
        proxy.buffer = "This is what the person wrote in the meantime, somewhere else in the document."
        let written = proxy.buffer

        machine.finishEditing(with: "Too late.", using: proxy)
        #expect(proxy.buffer == written)
        #expect(machine.snapshot.state == .ready)
        #expect(!machine.snapshot.showsTextActions)
    }

    @Test
    func `A long text is left alone once its hidden part may have changed`() {
        let spoken = "This is a long text that somebody said without a break, so that the app hands out only the last part of it."
        proxy.contextLimit = 50
        machine.insertSpoken(spoken, using: proxy)
        // What the keyboard itself did arrives late.
        proxy.buffer = ""
        machine.documentDidChange(proxy)
        proxy.buffer = spoken
        machine.documentDidChange(proxy)
        #expect(machine.snapshot.canEdit)

        // The person goes to the start and removes a word there.
        let later = Date.now + 5
        proxy.buffer = ""
        machine.documentDidChange(proxy, now: later)
        proxy.buffer = "Dear Ann. " + spoken.dropFirst(10)
        machine.documentDidChange(proxy, now: later)
        #expect(!machine.snapshot.canEdit)
        #expect(machine.beginEditing(.tidy, using: proxy) == nil)

        // Where the app shows all of it, it is still the same text.
        proxy.contextLimit = .max
        proxy.buffer = "Dear Ann. " + spoken
        machine.documentDidChange(proxy, now: later)
        #expect(machine.beginEditing(.tidy, using: proxy) == spoken)
    }

    @Test
    func `A long text is left alone after the keyboard was away`() {
        proxy.contextLimit = 50
        machine.insertSpoken("This is a long text that somebody said without a break, so that only the last part is there.", using: proxy)
        machine.keyboardDidDisappear()
        machine.syncDocument(proxy)
        #expect(!machine.snapshot.canEdit)
        machine.insertSpoken("And a new one.", using: proxy)
        #expect(machine.beginEditing(.tidy, using: proxy) == " And a new one.")
    }

    @Test
    func `White space around the text stays`() {
        proxy.buffer = "Hi Ann,"
        machine.insertSpoken("um see you", using: proxy)
        edit(into: "See you.")
        #expect(proxy.buffer == "Hi Ann, See you.")
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hi Ann, um see you")

        proxy.selectedText = "\n  old words \n\n"
        #expect(machine.beginEditing(.translate, using: proxy) == "\n  old words \n\n")
        machine.finishEditing(with: "new words\n", using: proxy)
        #expect(proxy.buffer == "Hi Ann, um see you\n  new words \n\n")
    }

    @Test
    func `There is nothing to edit in selected white space`() {
        proxy.selectedText = " \n"
        machine.syncDocument(proxy)
        #expect(!machine.snapshot.canEdit)
    }

    @Test
    func `A few characters are not enough to recognize a long text`() {
        machine.insertSpoken("This is a long text that somebody said.", using: proxy)
        proxy.contextLimit = 5
        machine.syncDocument(proxy)
        #expect(!machine.snapshot.canEdit)
    }

    @Test
    func `Selected text comes before the spoken text`() {
        machine.insertSpoken("Hello there. ", using: proxy)
        proxy.selectedText = "old words"
        #expect(machine.beginEditing(.translate, using: proxy) == "old words")
        machine.finishEditing(with: "new words", using: proxy)
        #expect(proxy.buffer == "Hello there. new words")
        #expect(machine.snapshot.showsUndo)
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hello there. old words")
    }

    @Test
    func `A selection that changed is left alone`() {
        proxy.buffer = "Hello "
        proxy.selectedText = "old words"
        #expect(machine.beginEditing(.tidy, using: proxy) == "old words")
        proxy.selectedText = "other words"
        machine.finishEditing(with: "new words", using: proxy)
        #expect(proxy.buffer == "Hello ")
        #expect(proxy.selectedText == "other words")
    }

    @Test
    func `Undo leaves a selection alone`() {
        machine.insertSpoken("um hello", using: proxy)
        edit(into: "Hello.")
        proxy.selectedText = "keep"
        machine.undo(using: proxy)
        #expect(proxy.buffer == "Hello.")
        #expect(proxy.selectedText == "keep")
    }

    @Test
    func `A failed edit changes nothing but the caption`() {
        machine.insertSpoken("um hello", using: proxy)
        #expect(machine.beginEditing(.tidy, using: proxy) == "um hello")
        machine.failEditing(.editFailed(.tidy, .usageLimit), using: proxy)
        #expect(proxy.buffer == "um hello")
        #expect(machine.snapshot.state == .ready)
        #expect(machine.snapshot.caption == String(localized: "The usage limit has been reached."))
        #expect(machine.snapshot.showsTextActions)

        machine.insertKey(" ", using: proxy)
        #expect(machine.snapshot.caption == nil)
    }

    // MARK: - Keys

    @Test
    func `Keys do nothing while recording, transcribing and editing`() {
        for state in [KeyboardVisualState.recording, .transcribing, .editing(.tidy)] {
            proxy.buffer = "text"
            machine.enter(state)
            machine.insertKey(" ", using: proxy)
            machine.deleteKey(using: proxy)
            #expect(proxy.buffer == "text")
        }
        for state in [KeyboardVisualState.ready, .retry(.offline), .unfinished, .transcript, .noFullAccess, .unavailable] {
            proxy.buffer = "text"
            machine.enter(state)
            machine.insertKey(" ", using: proxy)
            #expect(proxy.buffer == "text ")
            machine.deleteKey(using: proxy)
            #expect(proxy.buffer == "text")
            #expect(machine.snapshot.state == state)
        }
    }
}
