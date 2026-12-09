//
//  SearchContentControllerTests.swift
//  FlowDownUnitTests
//

@testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct SearchContentControllerTests {
    @MainActor
    private func makeSampleResults(count: Int = 3) -> [ConversationSearchResult] {
        (0 ..< count).map { index in
            let conversation = Conversation(deviceId: Storage.deviceId)
            conversation.update(\.objectId, to: "conv-\(index)")
            conversation.update(\.title, to: "Conversation \(index + 1)")
            let preview: String? = index == 1 ? nil : "Preview message \(index + 1)\nsecond line"
            return ConversationSearchResult(
                conversation: conversation,
                matchType: .recent,
                matchedText: "",
                messagePreview: preview,
            )
        }
    }

    @MainActor
    private func makeController(
        recent: [ConversationSearchResult]? = nil,
        searchHandler: @escaping (String) -> [ConversationSearchResult] = { _ in [] },
        isFloatingPanel: Bool = true,
        onResult: @escaping (Conversation.ID?) -> Void = { _ in },
    ) -> SearchContentController {
        let initialRecent = recent ?? makeSampleResults(count: 3)
        let controller = SearchContentController(
            callback: onResult,
            isFloatingPanel: isFloatingPanel,
            recentConversationsProvider: { initialRecent },
            searchConversationsProvider: searchHandler,
        )
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 540, height: 472)
        controller.view.layoutIfNeeded()
        return controller
    }

    @MainActor
    private func keyCommand(
        _ input: String,
        modifierFlags: UIKeyModifierFlags = [],
        on field: SpotlightSearchField,
    ) throws -> UIKeyCommand {
        let command = try #require(field.keyCommands?.first {
            $0.input == input && $0.modifierFlags == modifierFlags
        })
        #expect(command.wantsPriorityOverSystemBehavior)
        return command
    }

    @Test
    @MainActor
    func openState_loadsRecentConversationsAndHighlightsFirstRow() {
        let samples = makeSampleResults(count: 3)
        let controller = makeController(recent: samples)

        #expect(controller.searchResults.count == 3)
        #expect(controller.focusedIndexPath == IndexPath(row: 0, section: 0))
        #expect(controller.clearButton.isHidden)
        #expect(controller.statusView.isHidden)
        #expect(!controller.tableView.isHidden)
    }

    @Test
    @MainActor
    func cellConfiguration_hidesSubtitleWhenPreviewIsEmptyAndShowsShortcutBadges() {
        let samples = makeSampleResults(count: 10)
        let controller = makeController(recent: samples, isFloatingPanel: true)

        let firstCell = controller.tableView(
            controller.tableView,
            cellForRowAt: IndexPath(row: 0, section: 0),
        ) as? SearchContentController.SearchResultCell
        #expect(firstCell?.subtitleLabel.isHidden == false)
        #expect(firstCell?.subtitleLabel.text == "Preview message 1 second line")
        #expect(firstCell?.trailingLabel.isHidden == false)
        #expect(firstCell?.trailingLabel.text == "⌘1")

        let emptyPreviewCell = controller.tableView(
            controller.tableView,
            cellForRowAt: IndexPath(row: 1, section: 0),
        ) as? SearchContentController.SearchResultCell
        #expect(emptyPreviewCell?.subtitleLabel.isHidden == true)
        #expect(emptyPreviewCell?.trailingLabel.text == "⌘2")

        let tenthCell = controller.tableView(
            controller.tableView,
            cellForRowAt: IndexPath(row: 9, section: 0),
        ) as? SearchContentController.SearchResultCell
        #expect(tenthCell?.trailingLabel.isHidden == true)

        if UIDevice.current.userInterfaceIdiom == .phone {
            let sheetController = makeController(recent: samples, isFloatingPanel: false)
            #expect(!sheetController.showsShortcutBadges)
            let sheetCell = sheetController.tableView(
                sheetController.tableView,
                cellForRowAt: IndexPath(row: 0, section: 0),
            ) as? SearchContentController.SearchResultCell
            #expect(sheetCell?.trailingLabel.text?.hasPrefix("⌘") != true)
        }
    }

    @Test
    @MainActor
    func arrowKeys_moveHighlightAndResetOnQueryChange() throws {
        let samples = makeSampleResults(count: 3)
        let controller = makeController(
            recent: samples,
            searchHandler: { query in
                samples.filter { $0.conversation.title.localizedCaseInsensitiveContains(query) }
            },
        )
        let field = controller.searchField
        #expect(field.keyboardNavigationDelegate as? SearchContentController === controller)
        #expect(controller.focusedIndexPath == IndexPath(row: 0, section: 0))

        let downCommand = try keyCommand(UIKeyCommand.inputDownArrow, on: field)
        let upCommand = try keyCommand(UIKeyCommand.inputUpArrow, on: field)
        let downAction = try #require(downCommand.action)
        let upAction = try #require(upCommand.action)

        _ = field.perform(downAction)
        #expect(controller.focusedIndexPath == IndexPath(row: 1, section: 0))

        _ = field.perform(downAction)
        #expect(controller.focusedIndexPath == IndexPath(row: 2, section: 0))

        // Clamps at last row
        _ = field.perform(downAction)
        #expect(controller.focusedIndexPath == IndexPath(row: 2, section: 0))

        // Query change resets highlight back to row 0
        controller.applyQueryImmediately("Conversation")
        #expect(controller.focusedIndexPath == IndexPath(row: 0, section: 0))

        // Clamps at first row
        _ = field.perform(upAction)
        #expect(controller.focusedIndexPath == IndexPath(row: 0, section: 0))

        _ = field.perform(downAction)
        #expect(controller.focusedIndexPath == IndexPath(row: 1, section: 0))
        _ = field.perform(upAction)
        #expect(controller.focusedIndexPath == IndexPath(row: 0, section: 0))
    }

    @Test
    @MainActor
    func returnKey_immediatelySelectsHighlightedConversation() {
        let samples = makeSampleResults(count: 3)
        var selectedID: Conversation.ID?
        let controller = makeController(recent: samples) { id in
            selectedID = id
        }

        controller.didPressDownArrow()
        #expect(controller.focusedIndexPath == IndexPath(row: 1, section: 0))

        let shouldReturn = controller.textFieldShouldReturn(controller.searchField)
        #expect(shouldReturn == false)
        #expect(selectedID == "conv-1")
    }

    @Test
    @MainActor
    func escapeKey_immediatelyDismissesWithNil() throws {
        var callbackCount = 0
        var receivedID: Conversation.ID? = "sentinel"
        let controller = makeController { id in
            callbackCount += 1
            receivedID = id
        }

        let escapeCommand = try keyCommand(UIKeyCommand.inputEscape, on: controller.searchField)
        let escapeAction = try #require(escapeCommand.action)
        _ = controller.searchField.perform(escapeAction)

        #expect(callbackCount == 1)
        #expect(receivedID == nil)
    }

    @Test
    @MainActor
    func commandNumberShortcuts_selectInBoundsAndIgnoreOutOfBounds() throws {
        let samples = makeSampleResults(count: 3)
        var selectedID: Conversation.ID?
        let controller = makeController(recent: samples) { id in
            selectedID = id
        }

        // Out-of-bounds ⌘9 does nothing
        let cmd9 = try keyCommand("9", modifierFlags: [.command], on: controller.searchField)
        let cmd9Action = try #require(cmd9.action)
        _ = controller.searchField.perform(cmd9Action, with: cmd9)
        #expect(selectedID == nil)

        // In-bounds ⌘2 selects index 1 immediately
        let cmd2 = try keyCommand("2", modifierFlags: [.command], on: controller.searchField)
        let cmd2Action = try #require(cmd2.action)
        _ = controller.searchField.perform(cmd2Action, with: cmd2)
        #expect(selectedID == "conv-1")
    }

    @Test
    @MainActor
    func clearButtonAndEmptyNoResultsStates_behaveCorrectly() {
        let samples = makeSampleResults(count: 2)
        let controller = makeController(
            recent: samples,
            searchHandler: { _ in [] },
        )

        // Initial empty input: clear button hidden, recent list visible
        #expect(controller.clearButton.isHidden)
        #expect(controller.statusView.isHidden)
        let twoItemHeight = controller.preferredPanelHeight

        // Non-matching query: clear button visible, compact no-results state shown
        controller.applyQueryImmediately("nonexistent-query")
        #expect(!controller.clearButton.isHidden)
        #expect(!controller.statusView.isHidden)
        #expect(controller.tableView.isHidden)
        #expect(controller.focusedIndexPath == nil)
        #expect(!controller.statusSubtitleLabel.isHidden)
        #expect(controller.preferredPanelHeight < SearchContentController.maxFloatingPanelHeight)
        #expect(twoItemHeight < SearchContentController.maxFloatingPanelHeight)

        // Tap clear: text cleared, clear button hidden, recent list restored & row 0 highlighted
        controller.clearButtonTapped()
        #expect(controller.currentQueryText.isEmpty)
        #expect(controller.clearButton.isHidden)
        #expect(controller.statusView.isHidden)
        #expect(!controller.tableView.isHidden)
        #expect(controller.searchResults.count == 2)
        #expect(controller.focusedIndexPath == IndexPath(row: 0, section: 0))
    }

    @Test
    @MainActor
    func emptyDatabaseState_showsCompactSingleLineMessage() {
        let controller = makeController(recent: [])

        #expect(controller.searchResults.isEmpty)
        #expect(controller.focusedIndexPath == nil)
        #expect(!controller.statusView.isHidden)
        #expect(controller.tableView.isHidden)
        #expect(controller.statusSubtitleLabel.isHidden)
        #expect(controller.clearButton.isHidden)
    }
}
