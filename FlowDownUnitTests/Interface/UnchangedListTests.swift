import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import Storage
import Testing
import UIKit

/// The sidebar is told of every change anywhere, hundreds of times while conversations are being updated: it only does
/// something when a row, a section or what a row shows is another one.
@Suite(.serialized, .globalAppState)
@MainActor
struct UnchangedListTests {
    private func selected(in view: ConversationSelectionView) -> Conversation.ID? {
        view.tableView.indexPathForSelectedRow.flatMap { view.dataSource.itemIdentifier(for: $0) }
    }

    /// The conversation as it is, made at another time.
    private func moved(_ id: Conversation.ID, to creation: Date) throws -> Conversation {
        let now = try #require(ConversationManager.shared.conversations.value[id])
        let copy = Conversation.inMemory(id: id, creation: creation)
        copy.update(\.title, to: now.title)
        copy.update(\.icon, to: now.icon)
        return copy
    }

    @Test
    func `the same list published twenty times changes nothing and leaves the selected row alone`() async throws {
        try await SidebarBench.withList { view, ids in
            let conversations = ConversationManager.shared.conversations
            ChatSelection.shared.select(ids[2])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { selected(in: view) == ids[2] }
            try await SidebarBench.settle()
            let path = try #require(view.dataSource.indexPath(for: ids[2]))
            let cell = try #require(view.tableView.cellForRow(at: path) as? ConversationSelectionView.Cell)
            // Selecting or deselecting a row sets this colour again.
            cell.statusDot.backgroundColor = .magenta
            let applied = view.fullRebuildCount
            var configured: [Conversation.ID] = []
            view.onCellConfigured = { configured.append($0) }
            for _ in 0 ..< 20 {
                conversations.send(conversations.value)
                try await SidebarBench.settle()
            }
            #expect(view.fullRebuildCount == applied && configured.isEmpty)
            #expect(cell.statusDot.backgroundColor == .magenta && selected(in: view) == ids[2])
        }
    }

    @Test
    func `one changed title is one change, and only its row is drawn again`() async throws {
        try await SidebarBench.withList { view, ids in
            let conversations = ConversationManager.shared.conversations
            let applied = view.fullRebuildCount
            var configured: [Conversation.ID] = []
            view.onCellConfigured = { configured.append($0) }
            ConversationManager.shared.editConversation(identifier: ids[3]) { $0.update(\.title, to: "Another") }
            for _ in 0 ..< 3 {
                try await SidebarBench.settle()
                conversations.send(conversations.value)
            }
            try await SidebarBench.settle()
            #expect(view.fullRebuildCount == applied + 1)
            #expect(configured == [ids[3]] && view.lastReconfiguredIDs == [ids[3]])
            #expect(SidebarBench.title(of: ids[3], in: view) == "Another")
        }
    }

    @Test
    func `control: another order, another section and another selection are shown`() async throws {
        try await SidebarBench.withList { view, ids in
            let conversations = ConversationManager.shared.conversations
            ChatSelection.shared.select(ids[2])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { selected(in: view) == ids[2] }
            let order = SidebarBench.shown(in: view)
            let creation = try #require(conversations.value[order[0]]).creation

            // The last row first.
            var list = conversations.value
            let last = list.removeValue(forKey: order[5])
            try list.updateValue(#require(last), forKey: order[5], insertingAt: 0)
            conversations.send(list)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { SidebarBench.shown(in: view) == [order[5]] + order.dropLast() }
            #expect(selected(in: view) == ids[2])

            // One of the rows on another day: both days have a header now.
            #expect(view.tableView(view.tableView, viewForHeaderInSection: 0) == nil)
            var configured: Set<Conversation.ID> = []
            view.onCellConfigured = { configured.insert($0) }
            list[order[4]] = try moved(order[4], to: creation.addingTimeInterval(-86400 * 3))
            conversations.send(list)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { view.dataSource.snapshot().sectionIdentifiers.count == 2 }
            #expect(SidebarBench.shown(in: view).last == order[4] && configured == Set(ids), "the days are loaded again for their headers")
            #expect(view.tableView(view.tableView, viewForHeaderInSection: 0) != nil)

            ChatSelection.shared.select(ids[1])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { selected(in: view) == ids[1] }
        }
    }

    @Test
    func `the list changes without animation while conversations are being updated`() async throws {
        try await SidebarBench.withList { view, _ in
            let progress = DataAreaMigrationCoordinator.shared.progress
            let original = progress.value
            defer { progress.send(original) }
            @MainActor func isAnimated() -> Bool { view.tableView.visibleCells.contains { $0.layer.animationKeys()?.isEmpty == false } }
            #expect(!isAnimated())
            progress.send(MigrationProgress(phase: .conversations, completed: 1, total: 10))
            _ = FlowDownTestContext.makeConversation(title: "While updating")
            view.updateDataSource()
            view.layoutIfNeeded()
            #expect(!isAnimated())
            try await SidebarBench.settle()

            progress.send(original)
            _ = FlowDownTestContext.makeConversation(title: "After it")
            view.updateDataSource()
            view.layoutIfNeeded()
            #expect(isAnimated(), "control: otherwise a new row comes in with one")
        }
    }
}
