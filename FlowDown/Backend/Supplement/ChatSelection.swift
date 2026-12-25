import Combine
import Foundation
import Storage

extension NSError {
    static func localized(_ message: String, domain: String = "Model", code: Int = -1) -> NSError {
        NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

enum AnchorVersion {
    static let version: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    static let build: Int = .init(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
}

@MainActor
protocol KeyboardNavigationDelegate: AnyObject {
    func didPressUpArrow()
    func didPressDownArrow()
    func didPressEscape()
    func didPressCommandNumber(_ number: Int)
}

class ChatSelection {
    struct Options: OptionSet {
        let rawValue: Int
        static let collapseSidebar = Options(rawValue: 1 << 0)
        static let focusEditor = Options(rawValue: 1 << 1)
        static let none: Options = []
    }

    enum Selection: Equatable {
        case none
        case conversation(id: Conversation.ID, options: Options = .none)

        var identifier: Conversation.ID? {
            if case let .conversation(id, _) = self { return id }
            return nil
        }

        var options: Options {
            if case let .conversation(_, options) = self { return options }
            return .none
        }
    }

    static let shared = ChatSelection()
    private let subject = CurrentValueSubject<Selection, Never>(.none)
    let selection: AnyPublisher<Selection, Never>
    private var cancellables = Set<AnyCancellable>()

    init() {
        selection = subject.delay(for: .milliseconds(1), scheduler: DispatchQueue.main).eraseToAnyPublisher()
        // `AppDelegate` opens the data area a moment later. Without a chat to show before that, which ones there are is known then.
        if ConversationManager.shared.isOpeningDataArea, !ConversationManager.shared.isListingConversationFiles,
           ConversationManager.shared.usableConversations.isEmpty
        {
            ConversationManager.shared.files.startListing()
        }
        if ConversationManager.shared.isListingConversationFiles {
            // The 6.0 path in a data area (step 3): a conversation made there has no row, so the first one is known once
            // the launch has listed the conversation files.
            ConversationManager.shared.whenConversationFilesListed { [weak self] in
                guard let self, case .none = subject.value else { return }
                let manager = ConversationManager.shared
                subject.send(.conversation(id: manager.usableConversations.first?.id ?? manager.createNewConversation(autoSelect: false).id))
            }
        } else {
            let initialID = ConversationManager.shared.usableConversations.first?.id
                ?? legacyDB.conversationList().first?.id.lowercased()
                ?? ConversationManager.shared.createNewConversation(autoSelect: false).id
            subject.send(.conversation(id: initialID))
        }

        ConversationManager.shared.conversations
            .receive(on: DispatchQueue.main)
            .sink { [weak self] dict in
                // What arrives here is a moment old: the first conversation may have been made since.
                guard let self, dict.isEmpty, ConversationManager.shared.conversations.value.isEmpty else { return }
                guard !ConversationManager.shared.isListingConversationFiles,
                      MainActor.assumeIsolated({ ConversationSelectionView.autoCreatesInitialConversationWhenEmpty }) else { return }
                if case .none = subject.value { return }
                Logger.ui.infoFile("No conversations left, auto-creating a new conversation")
                subject.send(.conversation(id: ConversationManager.shared.createNewConversation(autoSelect: false).id))
            }
            .store(in: &cancellables)
    }

    func select(_ selection: Selection) {
        Logger.ui.debugFile("ChatSelection.select called with: \(selection.identifier.map(SyncLog.id) ?? "none")")
        subject.send(selection)
    }

    func select(_ conversationId: Conversation.ID?, options: Options = .none) {
        select(conversationId.map { .conversation(id: $0, options: options) } ?? .none)
    }

    /// The selection asked for most recently, which `selection` delivers a moment later.
    var latestSelection: Selection { subject.value }
}
