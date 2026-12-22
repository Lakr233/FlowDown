import Combine
import Foundation
import os
import Storage

/// The cold launch's first screen (Ato 6170). The current conversation, the conversation list, the models and the tools
/// load in parallel; the first screen waits for them for at most `budget`, and shows at once when all of them are
/// done sooner. What is still loading when it shows fills in where it is shown, and shows nothing until then (no
/// "Thinking…" row, no "No Model", no struck-through tools).
///
/// Main thread only: `finish` hops there when called from elsewhere.
final class LaunchLoadCoordinator {
    enum Part: String, CaseIterable {
        /// The current conversation's rows: opened, downloading or failed with its reason (`ConversationSession.LoadState`).
        case conversation
        /// The sidebar's conversation list (`ConversationManager.whenConversationFilesListed`).
        case conversationList
        /// The models (`ModelManager.adoptDataAreaLoad`).
        case models
        /// The tools (`MCPService.adoptDataAreaLoad`).
        case tools
    }

    /// The longest the first screen waits for the launch's loads. A constant: no setting changes it.
    static let budget: TimeInterval = 0.5
    /// After this long a part that never reported is taken as done, so nothing stays empty for good (a launch that was
    /// superseded, say); what it shows then is what is there.
    static let partTimeout: TimeInterval = 10

    static let shared = LaunchLoadCoordinator()

    /// The parts that have finished, in any order.
    let finishedParts = CurrentValueSubject<Set<Part>, Never>([])
    /// The first screen is shown: every part finished, or `budget` passed.
    let isPresented = CurrentValueSubject<Bool, Never>(false)
    private(set) var startedAt: Date?
    private(set) var presentedAt: Date?
    private var cancellables: Set<AnyCancellable> = []
    private var budgetWork: DispatchWorkItem?

    init() {}

    func isFinished(_ part: Part) -> Bool { finishedParts.value.contains(part) }
    var allFinished: Bool { finishedParts.value.isSuperset(of: Part.allCases) }

    /// Starts counting the budget (once).
    func start() {
        assert(Thread.isMainThread)
        guard startedAt == nil else { return }
        startedAt = Date()
        if allFinished { return present() }
        let work = DispatchWorkItem { [weak self] in self?.present() }
        budgetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.budget, execute: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.partTimeout) { [weak self] in
            guard let self, !allFinished else { return }
            let missing = Set(Part.allCases).subtracting(finishedParts.value).map(\.rawValue).sorted()
            Logger.app.errorFile("[Launch] still loading after \(Int(Self.partTimeout)) s: \(missing.joined(separator: ", ")); showing what is there")
            Part.allCases.forEach(finish)
        }
    }

    /// A part finished (it loaded, or failed with its reason shown).
    func finish(_ part: Part) {
        guard Thread.isMainThread else { return DispatchQueue.main.async { self.finish(part) } }
        guard !finishedParts.value.contains(part) else { return }
        var parts = finishedParts.value
        parts.insert(part)
        if let startedAt {
            Logger.app.infoFile("[Launch] \(part.rawValue) loaded after \(Int(Date().timeIntervalSince(startedAt) * 1000)) ms")
        }
        finishedParts.send(parts)
        if startedAt != nil, allFinished { present() }
    }

    private func present() {
        guard !isPresented.value else { return }
        budgetWork?.cancel()
        budgetWork = nil
        let now = Date()
        presentedAt = now
        if let startedAt {
            let waiting = Set(Part.allCases).subtracting(finishedParts.value).map(\.rawValue).sorted()
            Logger.app.infoFile("[Launch] first screen shown after \(Int(now.timeIntervalSince(startedAt) * 1000)) ms; still loading: \(waiting.isEmpty ? "nothing" : waiting.joined(separator: ", "))")
        }
        isPresented.send(true)
    }

    /// Runs `work` on the main thread once the first screen is shown (at once when it is).
    func whenPresented(_ work: @escaping () -> Void) {
        assert(Thread.isMainThread)
        if isPresented.value { return work() }
        isPresented.first { $0 }.sink { _ in work() }.store(in: &cancellables)
    }

    /// The app's launch (`MainController`): the list from the conversation files' listing, the current conversation from
    /// its session's load state, the models and the tools from their managers' first load. Starts the budget.
    func observeAppLaunch() {
        assert(Thread.isMainThread)
        guard startedAt == nil else { return }
        ConversationManager.shared.whenConversationFilesListed { [weak self] in self?.finish(.conversationList) }
        ChatSelection.shared.selection
            .compactMap(\.identifier)
            .map { ConversationSessionManager.shared.session(for: $0).loadState }
            .switchToLatest()
            .first { !$0.isLoading }
            .sink { [weak self] _ in self?.finish(.conversation) }
            .store(in: &cancellables)
        start()
    }
}
