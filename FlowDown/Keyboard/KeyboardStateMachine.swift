import Foundation
import UIKit

/// Protocol abstraction over `UITextDocumentProxy` so insertion, revert, and 4.4.1 bottom editing bar
/// behavior can be exhaustively verified in unit tests.
@MainActor
protocol KeyboardTextDocumentProxy: AnyObject {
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

    var documentContextBeforeInput: String? { proxyProvider()?.documentContextBeforeInput }
    var selectedText: String? { proxyProvider()?.selectedText }
    var hasText: Bool { proxyProvider()?.hasText ?? false }
    var returnKeyType: UIReturnKeyType { proxyProvider()?.returnKeyType ?? .default }
    func insertText(_ text: String) { proxyProvider()?.insertText(text) }
    func deleteBackward() { proxyProvider()?.deleteBackward() }
}

/// All 7 visual states of the FlowDown Voice Keyboard. Every transition preserves exact `272 pt` (portrait)
/// or `216 pt` (landscape) height with `0 pt` variance.
enum KeyboardVisualState: String, CaseIterable, Equatable, Sendable {
    case ready
    case recording
    case polishing
    case done
    case noaccess
    case fallback
    case recover
}

enum KeyboardFallbackReason: Equatable, Sendable {
    case lowMemory
    case microphonePermission
    case lockdownOrUnavailable
    case handshakeTimeout
}

struct KeyboardLastInsertion: Equatable, Sendable {
    let rawText: String
    let polishedText: String
    let subscriptionName: String
    var isShowingRaw: Bool

    var currentlyInsertedText: String {
        isShowingRaw ? rawText : polishedText
    }
}

struct KeyboardViewSnapshot: Equatable, Sendable {
    var visualState: KeyboardVisualState = .ready
    var selectedOption: KeyboardSubscriptionOption = .systemVoice
    var availableOptions: [KeyboardSubscriptionOption] = [.systemVoice]
    var isSubscriptionDrawerOpen: Bool = false
    var pendingCloudDisclosureAccount: KeyboardSubscriptionAccount?
    var stableTranscript: String = ""
    var volatileTranscript: String = ""
    var recordingSeconds: Int = 0
    var audioLevel: Float = 0
    var lastInsertion: KeyboardLastInsertion?
    var fallbackReason: KeyboardFallbackReason?
    var recoveryDraft: KeyboardRecoveryDraft?
    var statusNotice: String?
    var hasDocumentText: Bool = false
    var returnKeyType: UIReturnKeyType = .default
    var needsInputModeSwitchKey: Bool = false

    var rawDraftText: String {
        (stableTranscript + volatileTranscript).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var areBottomKeysInteractive: Bool {
        visualState != .recording && visualState != .polishing
    }
}

/// Pure, deterministic state machine for the FlowDown Voice Keyboard.
@MainActor
final class KeyboardStateMachine {
    private(set) var snapshot = KeyboardViewSnapshot() {
        didSet {
            if snapshot != oldValue {
                onSnapshotChanged?(snapshot)
            }
        }
    }

    var onSnapshotChanged: ((KeyboardViewSnapshot) -> Void)?

    // MARK: - Lifecycle & Configuration

    func configureEnvironment(
        hasFullAccess: Bool,
        options: [KeyboardSubscriptionOption],
        selectedOption: KeyboardSubscriptionOption,
        pendingRecovery: KeyboardRecoveryDraft?,
        needsInputModeSwitchKey: Bool,
        clearFallback: Bool = false,
    ) {
        var next = snapshot
        next.availableOptions = options.isEmpty ? [.systemVoice] : options
        next.selectedOption = selectedOption
        next.needsInputModeSwitchKey = needsInputModeSwitchKey

        if !hasFullAccess {
            next.visualState = .noaccess
            next.isSubscriptionDrawerOpen = false
            next.pendingCloudDisclosureAccount = nil
            next.statusNotice = nil
        } else if next.visualState != .recording && next.visualState != .polishing {
            if let pendingRecovery {
                next.recoveryDraft = pendingRecovery
                next.visualState = .recover
            } else if next.visualState == .noaccess || next.visualState == .recover || (clearFallback && next.visualState == .fallback) {
                next.recoveryDraft = nil
                next.fallbackReason = nil
                next.visualState = .ready
            }
        }
        snapshot = next
    }

    func updateDocumentState(hasText: Bool, returnKeyType: UIReturnKeyType) {
        var next = snapshot
        next.hasDocumentText = hasText
        next.returnKeyType = returnKeyType
        snapshot = next
    }

    func clearDoneState() {
        guard snapshot.visualState == .done || snapshot.lastInsertion != nil else { return }
        var next = snapshot
        if next.visualState == .done {
            next.visualState = .ready
        }
        next.lastInsertion = nil
        snapshot = next
    }

    func clearStaleDoneIfNeeded(using proxy: any KeyboardTextDocumentProxy) {
        guard snapshot.visualState == .done else { return }
        guard let insertion = snapshot.lastInsertion else {
            clearDoneState()
            return
        }
        if let selected = proxy.selectedText, !selected.isEmpty {
            clearDoneState()
            return
        }
        let before = proxy.documentContextBeforeInput ?? ""
        if !before.hasSuffix(insertion.currentlyInsertedText) {
            clearDoneState()
        }
    }

    func setSubscriptionDrawerOpen(_ isOpen: Bool) {
        if isOpen {
            guard snapshot.visualState != .recording,
                  snapshot.visualState != .polishing,
                  snapshot.visualState != .noaccess
            else { return }
        }
        var next = snapshot
        next.isSubscriptionDrawerOpen = isOpen
        if !isOpen {
            next.pendingCloudDisclosureAccount = nil
        }
        snapshot = next
    }

    func presentInlineCloudDisclosure(for account: KeyboardSubscriptionAccount) {
        guard snapshot.visualState != .recording,
              snapshot.visualState != .polishing,
              snapshot.visualState != .noaccess
        else { return }
        var next = snapshot
        next.isSubscriptionDrawerOpen = true
        next.pendingCloudDisclosureAccount = account
        snapshot = next
    }

    func cancelInlineCloudDisclosure() {
        guard snapshot.pendingCloudDisclosureAccount != nil else { return }
        var next = snapshot
        next.pendingCloudDisclosureAccount = nil
        snapshot = next
    }

    func selectSubscription(_ option: KeyboardSubscriptionOption) {
        var next = snapshot
        next.selectedOption = option
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.statusNotice = nil
        if next.visualState == .done {
            next.visualState = .ready
            next.lastInsertion = nil
        }
        snapshot = next
    }

    // MARK: - Recording & Polishing Transitions

    func beginRecording() {
        var next = snapshot
        next.visualState = .recording
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.stableTranscript = ""
        next.volatileTranscript = ""
        next.recordingSeconds = 0
        next.audioLevel = 0
        next.lastInsertion = nil
        next.recoveryDraft = nil
        next.statusNotice = nil
        next.fallbackReason = nil
        snapshot = next
    }

    func updateLiveTranscript(stable: String, volatile: String) {
        guard snapshot.visualState == .recording else { return }
        var next = snapshot
        next.stableTranscript = stable
        next.volatileTranscript = volatile
        snapshot = next
    }

    func updateRecordingMetrics(seconds: Int, audioLevel: Float) {
        guard snapshot.visualState == .recording else { return }
        var next = snapshot
        next.recordingSeconds = max(0, seconds)
        next.audioLevel = min(1, max(0, audioLevel))
        snapshot = next
    }

    func cancelRecording() {
        var next = snapshot
        next.visualState = .ready
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.stableTranscript = ""
        next.volatileTranscript = ""
        next.recordingSeconds = 0
        next.audioLevel = 0
        next.statusNotice = nil
        snapshot = next
    }

    func enterPolishing(rawDraft: String) {
        var next = snapshot
        next.visualState = .polishing
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.stableTranscript = rawDraft
        next.volatileTranscript = ""
        next.audioLevel = 0
        next.statusNotice = nil
        snapshot = next
    }

    func abortPolishing(recoveryDraft: KeyboardRecoveryDraft? = nil) {
        var next = snapshot
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.stableTranscript = ""
        next.volatileTranscript = ""
        next.recordingSeconds = 0
        next.audioLevel = 0
        next.statusNotice = nil
        if let recoveryDraft,
           !recoveryDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            next.recoveryDraft = recoveryDraft
            next.visualState = .recover
        } else {
            next.recoveryDraft = nil
            next.visualState = .ready
        }
        snapshot = next
    }

    func enterFallback(reason: KeyboardFallbackReason) {
        var next = snapshot
        next.visualState = .fallback
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.fallbackReason = reason
        next.audioLevel = 0
        next.statusNotice = nil
        snapshot = next
    }

    func enterRecovery(_ draft: KeyboardRecoveryDraft) {
        var next = snapshot
        next.visualState = .recover
        next.isSubscriptionDrawerOpen = false
        next.pendingCloudDisclosureAccount = nil
        next.recoveryDraft = draft
        next.audioLevel = 0
        snapshot = next
    }

    func dismissRecovery() {
        var next = snapshot
        next.recoveryDraft = nil
        next.visualState = .ready
        snapshot = next
    }

    func applyRecovery(using proxy: any KeyboardTextDocumentProxy) {
        guard let draft = snapshot.recoveryDraft else {
            dismissRecovery()
            return
        }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            proxy.insertText(text)
        }
        var next = snapshot
        next.recoveryDraft = nil
        next.visualState = .ready
        next.hasDocumentText = proxy.hasText
        snapshot = next
    }

    // MARK: - Text Insertion, Escape ("Use Original Now"), and Revert ("Revert to Original")

    func finishWithSystemVoiceText(_ text: String, using proxy: any KeyboardTextDocumentProxy, notice: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            proxy.insertText(trimmed)
        }
        var next = snapshot
        next.visualState = .ready
        next.stableTranscript = ""
        next.volatileTranscript = ""
        next.recordingSeconds = 0
        next.audioLevel = 0
        next.lastInsertion = nil
        next.statusNotice = notice
        next.hasDocumentText = proxy.hasText
        snapshot = next
    }

    func finishWithPolishedResult(
        rawText: String,
        outcome: KeyboardPolishOutcome,
        subscriptionName: String,
        using proxy: any KeyboardTextDocumentProxy,
    ) {
        let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch outcome {
        case let .polished(polishedText):
            let trimmedPolished = polishedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPolished.isEmpty else {
                let notice = trimmedRaw.isEmpty
                    ? Self.emptyRawNoticeMessage(for: .emptyOutput)
                    : Self.noticeMessage(for: .emptyOutput)
                finishWithSystemVoiceText(trimmedRaw, using: proxy, notice: notice)
                return
            }
            proxy.insertText(trimmedPolished)
            var next = snapshot
            next.stableTranscript = ""
            next.volatileTranscript = ""
            next.recordingSeconds = 0
            next.audioLevel = 0
            next.statusNotice = nil
            next.hasDocumentText = proxy.hasText
            if !trimmedRaw.isEmpty, trimmedRaw != trimmedPolished {
                next.lastInsertion = KeyboardLastInsertion(
                    rawText: trimmedRaw,
                    polishedText: trimmedPolished,
                    subscriptionName: subscriptionName,
                    isShowingRaw: false,
                )
                next.visualState = .done
            } else {
                next.lastInsertion = nil
                next.visualState = .ready
            }
            snapshot = next

        case let .fallbackToRaw(fallbackText, reason):
            let toInsert = fallbackText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? trimmedRaw
                : fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
            let notice = toInsert.isEmpty
                ? Self.emptyRawNoticeMessage(for: reason)
                : Self.noticeMessage(for: reason)
            finishWithSystemVoiceText(toInsert, using: proxy, notice: notice)
        }
    }

    /// Cancels in-flight polishing ("Use Original Now") and immediately inserts the system STT transcript.
    func useRawImmediately(rawText: String? = nil, using proxy: any KeyboardTextDocumentProxy) {
        let candidate = (rawText ?? snapshot.rawDraftText).trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty {
            proxy.insertText(candidate)
        }
        var next = snapshot
        next.visualState = .ready
        next.stableTranscript = ""
        next.volatileTranscript = ""
        next.recordingSeconds = 0
        next.audioLevel = 0
        next.lastInsertion = nil
        next.statusNotice = nil
        next.hasDocumentText = proxy.hasText
        snapshot = next
    }

    /// Toggles between polished text and original raw transcript using `textDocumentProxy`
    /// ("Revert to Original" / "Restore Polished").
    @discardableResult
    func toggleRevertLastInsertion(using proxy: any KeyboardTextDocumentProxy) -> Bool {
        guard var insertion = snapshot.lastInsertion else { return false }
        let current = insertion.currentlyInsertedText
        let replacement = insertion.isShowingRaw ? insertion.polishedText : insertion.rawText
        guard !current.isEmpty, !replacement.isEmpty else { return false }

        // Never deleteBackward while the user has an active selection (could destroy selected text).
        if let selected = proxy.selectedText, !selected.isEmpty {
            var next = snapshot
            next.lastInsertion = nil
            next.visualState = .ready
            snapshot = next
            return false
        }

        // Confirm the cursor is still directly after the text we inserted so we never delete unrelated user text.
        let before = proxy.documentContextBeforeInput ?? ""
        guard before.hasSuffix(current) else {
            var next = snapshot
            next.lastInsertion = nil
            next.visualState = .ready
            snapshot = next
            return false
        }

        for _ in 0 ..< current.count {
            proxy.deleteBackward()
        }
        proxy.insertText(replacement)

        insertion.isShowingRaw.toggle()
        var next = snapshot
        next.lastInsertion = insertion
        next.visualState = .done
        next.hasDocumentText = proxy.hasText
        snapshot = next
        return true
    }

    // MARK: - Bottom Utility Editing Row (Guideline 4.4.1 Always Functional in Ready/Done/NoAccess/Fallback/Recover)

    @discardableResult
    func handleInsertKey(_ text: String, using proxy: any KeyboardTextDocumentProxy) -> Bool {
        guard snapshot.areBottomKeysInteractive else { return false }
        proxy.insertText(text)
        clearDoneBannerAfterManualEdit(proxy: proxy)
        return true
    }

    @discardableResult
    func handleBackspaceKey(using proxy: any KeyboardTextDocumentProxy) -> Bool {
        guard snapshot.areBottomKeysInteractive else { return false }
        proxy.deleteBackward()
        clearDoneBannerAfterManualEdit(proxy: proxy)
        return true
    }

    @discardableResult
    func handleReturnKey(using proxy: any KeyboardTextDocumentProxy) -> Bool {
        guard snapshot.areBottomKeysInteractive else { return false }
        proxy.insertText("\n")
        clearDoneBannerAfterManualEdit(proxy: proxy)
        return true
    }

    private func clearDoneBannerAfterManualEdit(proxy: any KeyboardTextDocumentProxy) {
        var next = snapshot
        next.hasDocumentText = proxy.hasText
        if next.visualState == .done {
            next.visualState = .ready
            next.lastInsertion = nil
        }
        if next.statusNotice != nil {
            next.statusNotice = nil
        }
        snapshot = next
    }

    static func noticeMessage(for reason: KeyboardPolishFailureReason) -> String {
        switch reason {
        case .offline:
            String(localized: "Offline, original text inserted")
        case .timedOut:
            String(localized: "Timed out, original text inserted")
        case .authExpired:
            String(localized: "Sign-in expired, original text inserted")
        case .quotaOrRateLimited:
            String(localized: "Quota reached, original text inserted")
        case .serverError, .emptyOutput:
            String(localized: "Polishing unavailable, original text inserted")
        }
    }

    static func emptyRawNoticeMessage(for reason: KeyboardPolishFailureReason) -> String {
        switch reason {
        case .offline:
            String(localized: "Offline, could not transcribe audio")
        case .timedOut:
            String(localized: "Timed out, could not transcribe audio")
        case .authExpired:
            String(localized: "Sign-in expired, could not transcribe audio")
        case .quotaOrRateLimited:
            String(localized: "Quota reached, could not transcribe audio")
        case .serverError, .emptyOutput:
            String(localized: "Could not transcribe audio")
        }
    }

    static func formattedDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%d:%02d", mins, secs)
    }

    static func localizedReturnKeyTitle(for type: UIReturnKeyType) -> String {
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
