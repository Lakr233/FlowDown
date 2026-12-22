import Foundation
import Storage
import UIKit

/// The state a sidebar conversation row shows as a small dot at its trailing edge. Normal rows have none.
enum SidebarConversationRowStatus: Equatable {
    /// The package is not downloaded yet or is downloading from iCloud: gray dot.
    case downloading
    /// The package could not be downloaded or read: red dot.
    case unavailable
    /// iCloud could not download the package, with the reason it gave (`ConversationDownloadFailures`): red dot. It is
    /// still asked for, and the dot goes back to gray (or away) once a request goes through.
    case downloadFailed(String)
    /// The package is damaged, or a second copy of a conversation: red dot. The app never changes such a file.
    case problem(ConversationPackageProblem)

    /// Why the dot is there: the hover tool tip, the context menu title and part of the row's accessibility value.
    var reason: String {
        switch self {
        case .downloading: String(localized: "Downloading from iCloud")
        case .unavailable: String(localized: "Unable to Open Conversation")
        case let .problem(problem): problem.reason
        case let .downloadFailed(reason):
            String(localized: "Could not download from iCloud: \(MessageListView.downloadFailureReason(reason))")
        }
    }

    var dotColor: UIColor {
        switch self {
        case .downloading: .systemGray
        case .unavailable, .downloadFailed, .problem: .systemRed
        }
    }

    /// An unreadable (or failed) package wins over "not downloaded": downloading again will not fix what is there. A
    /// download iCloud refused wins over "downloading": the gray dot would hide why it does not arrive.
    static func resolve(isUnavailable: Bool, isDownloading: Bool, downloadFailure: String? = nil) -> SidebarConversationRowStatus? {
        if isUnavailable { return .unavailable }
        if let downloadFailure { return .downloadFailed(downloadFailure) }
        if isDownloading { return .downloading }
        return nil
    }

    /// The live status of a listed conversation, from the in-memory index (no disk I/O).
    @MainActor
    static func current(for id: Conversation.ID) -> SidebarConversationRowStatus? {
        #if DEBUG
            if let preview = SidebarRowStatusPreview.status(for: id) { return preview }
        #endif
        if let problem = ConversationIndex.packageProblem(ofRowId: id) { return .problem(problem) }
        let manager = ConversationManager.shared
        return resolve(
            isUnavailable: manager.isConversationUnreadable(id),
            isDownloading: manager.isConversationDownloading(id),
            downloadFailure: ConversationDownloadFailures.shared.failure(for: id),
        )
    }
}

extension ConversationPackageProblem {
    /// Why the file has a row of its own, for the row and the chat view.
    var reason: String {
        switch self {
        case .unreadable:
            String(localized: "This conversation file is damaged and cannot be read. FlowDown leaves it unchanged.")
        case .duplicate:
            String(localized: "Another file contains the same conversation. FlowDown uses the newer one and leaves this file unchanged.")
        }
    }
}

#if DEBUG
    /// Debug-only fixed row states for simulator screenshots: launch with `FLOWDOWN_SIDEBAR_ROW_STATUS_PREVIEW=1`.
    /// The 2nd and 3rd listed conversations show the gray dot and the 4th the red dot; when fewer than six
    /// conversations exist, sample ones are created first.
    enum SidebarRowStatusPreview {
        static let environmentKey = "FLOWDOWN_SIDEBAR_ROW_STATUS_PREVIEW"

        static var isEnabled: Bool { ProcessInfo.processInfo.environment[environmentKey] == "1" }

        /// `.some(nil)` means "normal row" while the preview is on; `nil` means the preview is off.
        @MainActor
        static func status(for id: Conversation.ID) -> SidebarConversationRowStatus?? {
            guard isEnabled else { return nil }
            let ordered = MenuCommands.sidebarOrderedIdentifiers(Array(ConversationManager.shared.conversations.value.values))
            switch ordered.firstIndex(of: id) {
            case 1, 2: return .some(.downloading)
            case 3: return .some(.unavailable)
            default: return .some(nil)
            }
        }

        private static let samples: [(String, String)] = [
            ("📮", "Buying a 110 yen stamp in Japanese"),
            ("👁️", "Why my left eye keeps twitching"),
            ("📞", "Google Fi rates for calls to China"),
            ("🎮", "Porting an iOS app to Switch"),
            ("🚇", "Where the subway station meme came from"),
            ("🗣️", "Directness in Chinese and Japanese culture"),
        ]

        @MainActor private static var didSeed = false

        @MainActor
        static func seedIfNeeded() {
            guard isEnabled, !didSeed else { return }
            didSeed = true
            Task { @MainActor in
                await ConversationManager.shared.conversationFilesListed()
                let manager = ConversationManager.shared
                guard manager.conversations.value.count < samples.count else { return }
                for (emoji, title) in samples.reversed() {
                    let conversation = manager.createNewConversation()
                    manager.editConversation(identifier: conversation.id) {
                        $0.update(\.title, to: title)
                        $0.update(\.icon, to: ConversationIcon.data(emoji: emoji))
                        $0.update(\.shouldAutoRename, to: false)
                    }
                }
            }
        }
    }
#endif
