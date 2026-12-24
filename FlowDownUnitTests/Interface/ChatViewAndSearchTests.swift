import CoreGraphics
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct SearchContentControllerTests {
    private func makeSampleResults(count: Int = 3) -> [ConversationSearchResult] {
        (0 ..< count).map { i in
            let conv = Conversation(deviceId: Storage.deviceId)
            conv.update(\.objectId, to: "conv-\(i)")
            conv.update(\.title, to: "Conversation \(i + 1)")
            return ConversationSearchResult(conversation: conv, matchType: .recent, matchedText: "", messagePreview: i == 1 ? nil : "Preview message \(i + 1)\nsecond line")
        }
    }

    private func makeController(recent: [ConversationSearchResult]? = nil, search: @escaping (String) -> [ConversationSearchResult] = { _ in [] }, floating: Bool = true, onResult: @escaping (Conversation.ID?) -> Void = { _ in }) -> SearchContentController {
        let initial = recent ?? makeSampleResults()
        let vc = SearchContentController(callback: onResult, isFloatingPanel: floating, recentConversationsProvider: { initial }, searchConversationsProvider: search)
        vc.loadViewIfNeeded()
        vc.view.frame = CGRect(x: 0, y: 0, width: 540, height: 472)
        vc.view.layoutIfNeeded()
        return vc
    }

    private func keyCommand(_ input: String, modifiers: UIKeyModifierFlags = [], on field: SpotlightSearchField) throws -> UIKeyCommand {
        let command = try #require(field.keyCommands?.first { $0.input == input && $0.modifierFlags == modifiers })
        #expect(command.wantsPriorityOverSystemBehavior)
        return command
    }

    private func cell(at row: Int, in vc: SearchContentController) -> SearchContentController.SearchResultCell? {
        vc.tableView(vc.tableView, cellForRowAt: IndexPath(row: row, section: 0)) as? SearchContentController.SearchResultCell
    }

    @Test
    func openStateCellsEmptyAndNoResultsStates() {
        let samples = makeSampleResults(count: 10)
        let vc = makeController(recent: samples)
        #expect(vc.searchResults.count == 10 && vc.focusedIndexPath == IndexPath(row: 0, section: 0) && vc.clearButton.isHidden && vc.statusView.isHidden && !vc.tableView.isHidden)

        let first = cell(at: 0, in: vc)
        #expect(first?.subtitleLabel.isHidden == false && first?.subtitleLabel.text == "Preview message 1 second line" && first?.trailingLabel.isHidden == false && first?.trailingLabel.text == "⌘1")
        let second = cell(at: 1, in: vc)
        #expect(second?.subtitleLabel.isHidden == true && second?.trailingLabel.text == "⌘2" && cell(at: 9, in: vc)?.trailingLabel.isHidden == true)

        if UIDevice.current.userInterfaceIdiom == .phone {
            let sheet = makeController(recent: samples, floating: false)
            #expect(!sheet.showsShortcutBadges && cell(at: 0, in: sheet)?.trailingLabel.text?.hasPrefix("⌘") != true)
        }

        let two = makeController(recent: makeSampleResults(count: 2))
        let twoItemHeight = two.preferredPanelHeight
        two.applyQueryImmediately("nonexistent-query")
        #expect(!two.clearButton.isHidden && !two.statusView.isHidden && two.tableView.isHidden && two.focusedIndexPath == nil && !two.statusSubtitleLabel.isHidden)
        #expect(two.preferredPanelHeight < SearchContentController.maxFloatingPanelHeight && twoItemHeight < SearchContentController.maxFloatingPanelHeight)

        two.clearButtonTapped()
        #expect(two.currentQueryText.isEmpty && two.clearButton.isHidden && two.statusView.isHidden && !two.tableView.isHidden && two.searchResults.count == 2 && two.focusedIndexPath == IndexPath(row: 0, section: 0))

        let emptyDB = makeController(recent: [])
        #expect(emptyDB.searchResults.isEmpty && emptyDB.focusedIndexPath == nil && !emptyDB.statusView.isHidden && emptyDB.tableView.isHidden && emptyDB.statusSubtitleLabel.isHidden && emptyDB.clearButton.isHidden)
    }

    @Test
    func keyboardNavigationReturnEscapeAndCommandShortcuts() throws {
        let samples = makeSampleResults()
        let nav = makeController(recent: samples, search: { q in samples.filter { $0.conversation.title.localizedCaseInsensitiveContains(q) } })
        let field = nav.searchField
        #expect(field.keyboardNavigationDelegate as? SearchContentController === nav && nav.focusedIndexPath == IndexPath(row: 0, section: 0))
        let down = try #require(keyCommand(UIKeyCommand.inputDownArrow, on: field).action)
        let up = try #require(keyCommand(UIKeyCommand.inputUpArrow, on: field).action)
        for expected in [1, 2, 2] {
            _ = field.perform(down)
            #expect(nav.focusedIndexPath == IndexPath(row: expected, section: 0))
        }
        nav.applyQueryImmediately("Conversation")
        #expect(nav.focusedIndexPath == IndexPath(row: 0, section: 0))
        for (action, expected) in [(up, 0), (down, 1), (up, 0)] {
            _ = field.perform(action)
            #expect(nav.focusedIndexPath == IndexPath(row: expected, section: 0))
        }

        var selectedID: Conversation.ID?
        let ret = makeController(recent: samples, onResult: { selectedID = $0 })
        ret.didPressDownArrow()
        #expect(ret.focusedIndexPath == IndexPath(row: 1, section: 0) && !ret.textFieldShouldReturn(ret.searchField) && selectedID == "conv-1")

        var escapes = 0, receivedID: Conversation.ID? = "sentinel"
        let esc = makeController(onResult: { id in
            escapes += 1
            receivedID = id
        })
        let escAction = try #require(keyCommand(UIKeyCommand.inputEscape, on: esc.searchField).action)
        _ = esc.searchField.perform(escAction)
        #expect(escapes == 1 && receivedID == nil)

        var cmdSelected: Conversation.ID?
        let cmd = makeController(recent: samples, onResult: { cmdSelected = $0 })
        let cmd9 = try keyCommand("9", modifiers: [.command], on: cmd.searchField)
        let cmd9Action = try #require(cmd9.action)
        _ = cmd.searchField.perform(cmd9Action, with: cmd9)
        #expect(cmdSelected == nil)
        let cmd2 = try keyCommand("2", modifiers: [.command], on: cmd.searchField)
        let cmd2Action = try #require(cmd2.action)
        _ = cmd.searchField.perform(cmd2Action, with: cmd2)
        #expect(cmdSelected == "conv-1")
    }
}

@Suite(.serialized)
@MainActor
struct ChatViewTests {
    @Test
    func prepareForReuse_executingConversation_keepsListViewInHierarchy() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let first = FlowDownTestContext.makeConversation(title: "Chat View A \(UUID().uuidString.prefix(8))")
        let second = FlowDownTestContext.makeConversation(title: "Chat View B \(UUID().uuidString.prefix(8))")
        ConversationManager.shared.scanAll()
        defer {
            ConversationManager.shared.deleteConversation(identifier: first.id)
            ConversationManager.shared.deleteConversation(identifier: second.id)
        }

        let controller = UIViewController()
        let chatView = ChatView()
        chatView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.addSubview(chatView)
        chatView.use(conversation: first.id)
        let firstList = try #require(chatView.currentMessageListView)
        #expect(firstList.superview === chatView)

        ConversationSessionManager.shared.markSessionExecuting(first.id)
        defer { ConversationSessionManager.shared.markSessionCompleted(first.id) }
        chatView.prepareForReuse()
        chatView.use(conversation: second.id)
        #expect(firstList.superview === chatView && firstList.isHidden && owningViewController(of: firstList) === controller)

        chatView.prepareForReuse()
        chatView.use(conversation: first.id)
        #expect(chatView.currentMessageListView === firstList && firstList.superview === chatView && !firstList.isHidden)
    }

    #if !targetEnvironment(macCatalyst)
        @Test(arguments: [
            (CGRect(x: 0, y: 0, width: 466, height: 678), UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 54), CGFloat(60), CGFloat(76), CGFloat(180), CGFloat(372), CGFloat(180), CGFloat(206)),
            (CGRect(x: 0, y: 0, width: 466, height: 678), UIEdgeInsets(top: 0, left: 54, bottom: 34, right: 0), CGFloat(60), CGFloat(76), CGFloat(180), CGFloat(372), CGFloat(180), CGFloat(260)),
            (CGRect(x: 0, y: 0, width: 852, height: 393), UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59), CGFloat(56), CGFloat(72), CGFloat(900), CGFloat(694), CGFloat(694), CGFloat(426)),
        ])
        func pullHintAndIndicator_respectSafeArea(row: (bounds: CGRect, insets: UIEdgeInsets, titleBottom: CGFloat, topInset: CGFloat, fitW: CGFloat, maxW: CGFloat, outW: CGFloat, centerX: CGFloat)) {
            var measuredMaxWidth: CGFloat = 0
            let layout = ChatView.pullHintLayout(bounds: row.bounds, safeAreaInsets: row.insets, titleBottom: row.titleBottom, listTopInset: row.topInset, overscroll: 60) { maxW in
                measuredMaxWidth = maxW
                return CGSize(width: row.fitW, height: 18)
            }
            #expect(measuredMaxWidth == row.maxW && layout.center.x == row.centerX && layout.size == CGSize(width: row.outW, height: 18) && layout.alpha == 1)
            #expect(Indicator.safeHorizontalCenterX(bounds: row.bounds, safeAreaInsets: row.insets) == row.centerX)
        }

        @Test
        func pullHintLabel_followsSafeAreaChangesWhileVisible() throws {
            try withWindow(size: CGSize(width: 466, height: 678), makeKey: true) { _, controller in
                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                chatView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                controller.view.addSubview(chatView)

                controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 54)
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                chatView.updatePullHint(.init(hint: .pull, overscroll: 50, crossedThreshold: false))
                let rightCenterX = chatView.title.backgroundContainer.frame.midX
                #expect(abs(chatView.pullHintLabel.center.x - rightCenterX) < 0.5)

                controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 54, bottom: 0, right: 0)
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                let leftCenterX = chatView.title.backgroundContainer.frame.midX
                #expect(leftCenterX != rightCenterX && abs(chatView.pullHintLabel.center.x - leftCenterX) < 0.5)
            }
        }
    #endif

    private func owningViewController(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }
}

struct PullToNewConversationTests {
    private let threshold = PullToNewConversation.defaultThreshold

    private func runPull(_ offsets: [CGFloat], start: CGFloat = 0, cancel: Bool = false) -> (updates: [PullToNewConversation.Update], triggered: Bool, afterRelease: PullToNewConversation.Update, repeatEnd: Bool) {
        var tracker = PullToNewConversation()
        tracker.beginDragging(overscroll: start)
        let updates = offsets.map { tracker.update(overscroll: $0, isTracking: true) }
        if cancel { tracker.cancel() }
        let endOffset = offsets.last ?? start
        let triggered = tracker.endDragging(overscroll: endOffset)
        let repeatEnd = tracker.endDragging(overscroll: endOffset)
        let afterRelease = tracker.update(overscroll: 30, isTracking: false)
        return (updates, triggered, afterRelease, repeatEnd)
    }

    @Test
    func pullHintsHapticsReleaseMomentumStartPositionAndCancel() {
        let below = runPull([5, 20, 40, threshold - 1])
        #expect(below.updates.allSatisfy { $0.hint == .pull && !$0.crossedThreshold } && below.updates.last?.overscroll == threshold - 1 && !below.triggered && below.afterRelease.hint == nil)
        #expect(runPull([0]).updates == [.init(hint: nil, overscroll: 0, crossedThreshold: false)])

        let crossed = runPull([40, threshold - 1, threshold, threshold + 10, threshold + 40, threshold + 20])
        #expect(crossed.updates.count(where: \.crossedThreshold) == 1 && crossed.updates[2].crossedThreshold && crossed.updates[2...].allSatisfy { $0.hint == .release })

        let jitter = runPull([threshold, threshold - 2, threshold + 1, threshold - 3, threshold])
        #expect(jitter.updates.count(where: \.crossedThreshold) == 1 && jitter.updates.allSatisfy { $0.hint == .release })

        let reCross = runPull([threshold + 5, threshold - 30, threshold + 5])
        #expect(reCross.updates.map(\.hint) == [.release, .pull, .release] && reCross.updates.map(\.crossedThreshold) == [true, false, true])

        #expect(!runPull([threshold + 20, 30]).triggered)
        let triggered = runPull([40, threshold + 12])
        #expect(triggered.triggered && !triggered.repeatEnd)

        let belowTop = runPull([-300, -10, 0, 50, threshold + 30], start: -600)
        #expect(belowTop.updates.allSatisfy { $0.hint == nil && !$0.crossedThreshold } && !belowTop.triggered)

        let midBounce = runPull([threshold + 5], start: 25)
        #expect(midBounce.updates.last?.hint == .release && midBounce.triggered)
        #expect(!runPull([threshold + 10], cancel: true).triggered)

        var fling = PullToNewConversation()
        fling.beginDragging(overscroll: -2400)
        _ = fling.update(overscroll: -2300, isTracking: true)
        let flingEnded = fling.endDragging(overscroll: -2200)
        let momentum = [-800, -100, 0, 40, threshold + 30, 20, 0].map { fling.update(overscroll: $0, isTracking: false) }
        #expect(!flingEnded && momentum.allSatisfy { $0.hint == nil && !$0.crossedThreshold })
    }
}

struct ConversationSelectionViewTests {
    @Test(arguments: [
        ("x", ["a", "b"], Set(["a", "b"]), "a"),
        ("b", ["a", "b"], Set(["a", "b"]), nil),
        (nil, ["a", "b"], Set(["a", "b"]), "a"),
        (nil, ["a", "b"], Set(["b"]), nil),
        (nil, [], Set(["a"]), nil),
        ("x", ["a", "b"], Set(["c"]), nil),
    ] as [(String?, [String], Set<String>, String?)])
    @MainActor
    func selectionReconcile_matrix(row: (selected: String?, displayed: [String], available: Set<String>, expected: String?)) {
        #expect(ConversationSelectionView.replacementSelection(for: row.selected, displayed: row.displayed, isAvailable: { row.available.contains($0) }) == row.expected)
    }
}
