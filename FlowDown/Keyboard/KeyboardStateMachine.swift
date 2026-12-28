import Foundation
import UIKit

/// The part of `UITextDocumentProxy` the keyboard uses, so tests can stand in for the app being typed in.
@MainActor
protocol KeyboardTextDocumentProxy: AnyObject {
    /// Another one after the person went to another text field.
    var documentIdentifier: UUID? { get }
    var documentContextBeforeInput: String? { get }
    var selectedText: String? { get }
    var hasText: Bool { get }
    var returnKeyType: UIReturnKeyType { get }
    func insertText(_ text: String)
    func deleteBackward()
}

extension KeyboardTextDocumentProxy {
    var selectedText: String? { nil }
}

final class UITextDocumentProxyAdapter: KeyboardTextDocumentProxy {
    private let proxyProvider: () -> (any UITextDocumentProxy)?

    init(proxyProvider: @escaping () -> (any UITextDocumentProxy)?) {
        self.proxyProvider = proxyProvider
    }

    /// Not read as a Swift property, which crashes while there is no document.
    var documentIdentifier: UUID? {
        let getter = #selector(getter: UITextDocumentProxy.documentIdentifier)
        guard let proxy = proxyProvider() as? NSObject, proxy.responds(to: getter) else { return nil }
        return proxy.perform(getter)?.takeUnretainedValue() as? UUID
    }

    var documentContextBeforeInput: String? { proxyProvider()?.documentContextBeforeInput }
    var selectedText: String? { proxyProvider()?.selectedText }
    var hasText: Bool { proxyProvider()?.hasText ?? false }
    var returnKeyType: UIReturnKeyType { proxyProvider()?.returnKeyType ?? .default }
    func insertText(_ text: String) { proxyProvider()?.insertText(text) }
    func deleteBackward() { proxyProvider()?.deleteBackward() }
}

/// The text that was just spoken, and what Tidy and Translate made of it.
struct KeyboardSpokenText: Equatable, Sendable {
    /// The first is what was said, the last is what the document contains now.
    private(set) var versions: [String] = []
    /// The cursor was elsewhere, or the keyboard was away. What an app does not show may have changed since then.
    var wasLeft = false

    var current: String { versions.last ?? "" }
    var canUndo: Bool { versions.count > 1 }
    var previous: String? { canUndo ? versions[versions.count - 2] : nil }

    /// Speaking again right after belongs to the same text, in every version of it.
    mutating func append(_ text: String) {
        versions = versions.isEmpty ? [text] : versions.map { $0 + text }
        wasLeft = false
    }

    mutating func replace(with text: String) { versions.append(text) }
    mutating func undo() { if canUndo { versions.removeLast() } }

    /// Whether the text still stands directly before the cursor. Apps may hand out only the end of a long text; then
    /// that end has to match, be long enough not to match something else, and never have been out of sight.
    func isBefore(cursorContext context: String?) -> Bool {
        guard !current.isEmpty, let context, !context.isEmpty else { return false }
        return context.hasSuffix(current) || (!wasLeft && context.count >= 12 && current.hasSuffix(context))
    }
}

/// What the circle in the middle does. The layout is the same in every state.
enum KeyboardVisualState: Equatable, Sendable {
    case ready
    case recording
    case transcribing
    case editing(KeyboardTextAction)
    /// The last recording has no text yet: it failed just now, or an earlier session ended before.
    case retry(KeyboardServiceFailure)
    case unfinished
    /// Text of a recording made inside FlowDown.
    case transcript
    case noFullAccess
    /// The microphone cannot be used here: no permission, too little memory, or the system refused.
    case unavailable

    var isBusy: Bool {
        switch self {
        case .recording, .transcribing, .editing: true
        default: false
        }
    }
}

/// Shown below the circle for a few seconds.
enum KeyboardNotice: Equatable, Sendable {
    case nothingHeard
    case chooseModel
    /// The text is in, but one of the languages was not listened for.
    case speechNotAllowed
    case editFailed(KeyboardTextAction, KeyboardServiceFailure)
}

struct KeyboardViewSnapshot: Equatable, Sendable {
    var state: KeyboardVisualState = .ready
    var notice: KeyboardNotice?
    var recordingSeconds = 0
    var audioLevel: Float = 0
    /// There is text for Tidy and Translate.
    var canEdit = false
    var canUndo = false
    var returnKeyType: UIReturnKeyType = .default
    var needsInputModeSwitchKey = false

    var showsCancel: Bool {
        switch state {
        case .recording, .transcribing, .retry, .unfinished, .transcript: true
        default: false
        }
    }

    var showsTextActions: Bool {
        switch state {
        case .ready: canEdit
        case .editing: true
        default: false
        }
    }

    var showsUndo: Bool { state == .ready && canEdit && canUndo }

    /// Typing would move the cursor away from where the text belongs.
    var areKeysEnabled: Bool { !state.isBusy }

    /// Only the time, a reason, or what the person has to do. Never an explanation of the keyboard.
    var caption: String? {
        switch state {
        case .recording: Self.duration(seconds: recordingSeconds)
        case .transcribing, .editing: nil
        case let .retry(failure): Self.message(for: failure)
        case .unfinished: String(localized: "Your last recording is not transcribed yet. Tap to continue.")
        case .transcript: String(localized: "Your recording is ready. Tap to insert.")
        case .noFullAccess: String(localized: "Allow Full Access to speak. Tap to open Settings.")
        case .unavailable: String(localized: "Recording is unavailable here. Tap to record in FlowDown.")
        case .ready:
            switch notice {
            case .none: nil
            case .nothingHeard: String(localized: "Nothing was heard. Tap to try again.")
            case .chooseModel: String(localized: "Choose a model for text actions. Tap to open Settings.")
            case .speechNotAllowed: Self.message(for: .speechNotAllowed)
            case .editFailed(_, .offline): Self.message(for: .offline)
            case .editFailed(_, .signInExpired): Self.message(for: .signInExpired)
            case .editFailed(_, .usageLimit): Self.message(for: .usageLimit)
            case .editFailed: String(localized: "The text could not be processed.")
            }
        }
    }

    var accessibilityLabel: String {
        switch state {
        case .recording: String(localized: "Tap to finish")
        case .transcribing: String(localized: "Transcribing…")
        default: caption ?? String(localized: "Tap or hold to speak")
        }
    }

    private static func message(for failure: KeyboardServiceFailure) -> String {
        switch failure {
        case .offline: String(localized: "No network. Tap to try again.")
        case .signInExpired: String(localized: "Sign-in has expired. Tap to open FlowDown.")
        case .usageLimit: String(localized: "The usage limit has been reached.")
        case .refused: String(localized: "ChatGPT refused the request. Switch to System Voice in Settings.")
        case .speechNotAllowed: String(localized: "Allow Speech Recognition to speak. Tap to open Settings.")
        case .nothingHeard: String(localized: "Nothing was heard. Tap to try again.")
        case .timedOut, .failed: String(localized: "Transcription failed. Tap to try again.")
        }
    }

    static func duration(seconds: Int) -> String {
        String(format: "%d:%02d", max(0, seconds) / 60, max(0, seconds) % 60)
    }
}

/// Every change of the keyboard, without audio, network or views.
@MainActor
final class KeyboardStateMachine {
    private(set) var snapshot = KeyboardViewSnapshot() {
        didSet { if snapshot != oldValue { onSnapshotChanged?(snapshot) } }
    }

    private(set) var spokenText = KeyboardSpokenText()
    /// Apps report a change of the keyboard's own a moment later, and step by step.
    static let ownChangeDuration: TimeInterval = 1
    private var lastOwnChange = Date.distantPast
    /// Set while Tidy or Translate works on text the person selected instead of on the spoken text.
    private var selection: String?

    var onSnapshotChanged: ((KeyboardViewSnapshot) -> Void)?

    // MARK: - What surrounds the keyboard

    func configure(
        hasFullAccess: Bool,
        pending: KeyboardPendingRecording?,
        needsInputModeSwitchKey: Bool,
        isAppearing: Bool = false,
    ) {
        var next = snapshot
        next.needsInputModeSwitchKey = needsInputModeSwitchKey
        if !hasFullAccess {
            next.state = .noFullAccess
        } else if !next.state.isBusy {
            switch (pending, next.state) {
            case (.recording, .retry) where !isAppearing: break
            case (.recording, _): next.state = .unfinished
            case (.transcript, _): next.state = .transcript
            case (nil, .unavailable) where !isAppearing: break
            case (nil, _): next.state = .ready
            }
        }
        snapshot = next
    }

    func syncDocument(_ proxy: any KeyboardTextDocumentProxy) {
        var next = snapshot
        next.returnKeyType = proxy.returnKeyType
        let selected = proxy.selectedText ?? ""
        next.canEdit = selected.isEmpty
            ? spokenText.isBefore(cursorContext: proxy.documentContextBeforeInput)
            : selected.contains { !$0.isWhitespace }
        next.canUndo = selected.isEmpty && spokenText.canUndo
        snapshot = next
    }

    /// The person or the app changed the text, or moved the cursor.
    func documentDidChange(_ proxy: any KeyboardTextDocumentProxy, now: Date = .now) {
        if now.timeIntervalSince(lastOwnChange) > Self.ownChangeDuration,
           !spokenText.isBefore(cursorContext: proxy.documentContextBeforeInput)
        { spokenText.wasLeft = true }
        syncDocument(proxy)
    }

    func keyboardDidDisappear() { spokenText.wasLeft = true }

    // MARK: - Speaking

    func beginRecording() {
        update {
            $0.state = .recording
            $0.notice = nil
            $0.recordingSeconds = 0
            $0.audioLevel = 0
        }
    }

    func updateRecording(seconds: Int, audioLevel: Float) {
        guard snapshot.state == .recording else { return }
        update {
            $0.recordingSeconds = max(0, seconds)
            $0.audioLevel = min(1, max(0, audioLevel))
        }
    }

    func enter(_ state: KeyboardVisualState) {
        update {
            $0.state = state
            $0.notice = nil
            $0.audioLevel = 0
        }
    }

    /// Inserts exactly what was heard. Only a space is added between two texts of a language that writes spaces.
    func insertSpoken(_ text: String, using proxy: any KeyboardTextDocumentProxy) {
        let hasSelection = !(proxy.selectedText ?? "").isEmpty
        let context = proxy.documentContextBeforeInput
        if hasSelection || !spokenText.isBefore(cursorContext: context) { spokenText = KeyboardSpokenText() }
        let inserted = (hasSelection ? "" : Self.space(between: context, and: text)) + text
        proxy.insertText(inserted)
        lastOwnChange = .now
        spokenText.append(inserted)
        enter(.ready)
        syncDocument(proxy)
    }

    static func space(between context: String?, and text: String) -> String {
        guard let last = context?.last, let first = text.first,
              last.isLetter || last.isNumber || ".,!?;:…)\"”".contains(last), first.isLetter || first.isNumber,
              !LegacySpeechTranscript.isChineseOrJapanese(last), !LegacySpeechTranscript.isChineseOrJapanese(first)
        else { return "" }
        return " "
    }

    // MARK: - Tidy, Translate and Undo

    /// The text to edit: the selection, or what was just spoken.
    func beginEditing(_ action: KeyboardTextAction, using proxy: any KeyboardTextDocumentProxy) -> String? {
        guard snapshot.state == .ready else { return nil }
        syncDocument(proxy)
        guard snapshot.canEdit else { return nil }
        let selected = proxy.selectedText ?? ""
        selection = selected.isEmpty ? nil : selected
        enter(.editing(action))
        return selection ?? spokenText.current
    }

    /// Replaces the text only if it is still where it was.
    func finishEditing(with answer: String, using proxy: any KeyboardTextDocumentProxy) {
        guard case .editing = snapshot.state else { return }
        let text = Self.keepingEdges(of: selection ?? spokenText.current, around: answer)
        if let selection {
            if proxy.selectedText == selection {
                proxy.insertText(text)
                lastOwnChange = .now
                spokenText = KeyboardSpokenText()
                spokenText.append(selection)
                spokenText.replace(with: text)
            }
        } else if replaceSpoken(with: text, using: proxy) {
            spokenText.replace(with: text)
        }
        endEditing(using: proxy)
    }

    /// Models answer without the white space around a text, which separates it from the rest of the document.
    static func keepingEdges(of original: String, around text: String) -> String {
        let start = original.prefix(while: \.isWhitespace)
        let end = original.reversed().prefix(while: \.isWhitespace).reversed()
        return String(start) + text.trimmingCharacters(in: .whitespacesAndNewlines) + String(end)
    }

    func failEditing(_ notice: KeyboardNotice?, using proxy: any KeyboardTextDocumentProxy) {
        endEditing(using: proxy)
        show(notice)
    }

    private func endEditing(using proxy: any KeyboardTextDocumentProxy) {
        selection = nil
        enter(.ready)
        syncDocument(proxy)
    }

    func undo(using proxy: any KeyboardTextDocumentProxy) {
        guard snapshot.state == .ready, let previous = spokenText.previous else { return }
        if replaceSpoken(with: previous, using: proxy) { spokenText.undo() }
        update { $0.notice = nil }
        syncDocument(proxy)
    }

    private func replaceSpoken(with text: String, using proxy: any KeyboardTextDocumentProxy) -> Bool {
        guard (proxy.selectedText ?? "").isEmpty,
              spokenText.isBefore(cursorContext: proxy.documentContextBeforeInput)
        else { return false }
        for _ in spokenText.current { proxy.deleteBackward() }
        proxy.insertText(text)
        lastOwnChange = .now
        return true
    }

    func show(_ notice: KeyboardNotice?) {
        update { $0.notice = notice }
    }

    // MARK: - Keys

    func insertKey(_ text: String, using proxy: any KeyboardTextDocumentProxy) {
        typed(using: proxy) { proxy.insertText(text) }
    }

    func deleteKey(using proxy: any KeyboardTextDocumentProxy) {
        typed(using: proxy) { proxy.deleteBackward() }
    }

    private func typed(using proxy: any KeyboardTextDocumentProxy, _ change: () -> Void) {
        guard snapshot.areKeysEnabled else { return }
        change()
        spokenText = KeyboardSpokenText()
        update { $0.notice = nil }
        syncDocument(proxy)
    }

    private func update(_ change: (inout KeyboardViewSnapshot) -> Void) {
        var next = snapshot
        change(&next)
        snapshot = next
    }

    static func returnKeyTitle(for type: UIReturnKeyType) -> String {
        switch type {
        case .send: String(localized: "Send")
        case .search: String(localized: "Search")
        case .go: String(localized: "Go")
        case .done: String(localized: "Done")
        case .next: String(localized: "Next")
        case .join: String(localized: "Join")
        case .continue: String(localized: "Continue")
        default: String(localized: "Return")
        }
    }
}
