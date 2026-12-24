import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

/// Sidebar conversation rows: one line (icon + title), state shown only as a small dot at the trailing edge.
@Suite(.serialized, .globalAppState)
@MainActor
struct SidebarConversationRowTests {
    private static let light = UITraitCollection(userInterfaceStyle: .light)
    private static let dark = UITraitCollection(userInterfaceStyle: .dark)

    private struct SimulatedSendFailure: LocalizedError {
        var errorDescription: String? { "Simulated generation error" }
    }

    private func conversation(_ title: String, emoji: String? = "📮") -> Conversation {
        let conv = Conversation.inMemory(id: UUID().uuidString.lowercased(), creation: Date())
        conv.update(\.title, to: title)
        if let emoji { conv.update(\.icon, to: ConversationIcon.data(emoji: emoji)) }
        return conv
    }

    private func labels(in view: UIView) -> [UILabel] {
        view.subviews.flatMap { sub -> [UILabel] in
            (sub as? UILabel).map { [$0] + labels(in: $0) } ?? labels(in: sub)
        }
    }

    private func sameColor(_ lhs: UIColor?, _ rhs: UIColor) -> Bool {
        guard let lhs else { return false }
        return lhs.resolvedColor(with: Self.light) == rhs.resolvedColor(with: Self.light)
            && lhs.resolvedColor(with: Self.dark) == rhs.resolvedColor(with: Self.dark)
    }

    private func fittingHeight(_ cell: ConversationSelectionView.Cell) -> CGFloat {
        cell.frame = CGRect(x: 0, y: 0, width: 280, height: 200)
        cell.layoutIfNeeded()
        return cell.contentView.systemLayoutSizeFitting(
            CGSize(width: 280, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        ).height
    }

    private func makeMountedSelectionView() async -> (window: UIWindow, selectionView: ConversationSelectionView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        let selectionView = ConversationSelectionView()
        selectionView.frame = window.bounds
        window.addSubview(selectionView)
        selectionView.updateDataSource()
        window.layoutIfNeeded()
        // Let the post-updateDataSource Task settle before observing incremental executing updates.
        try? await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        return (window, selectionView)
    }

    // MARK: - Pure State

    @Test
    func `status resolves priority order unavailable downloadFailed generating downloading and normal`() {
        // 5) Otherwise nil
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: false) == nil)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: false, downloadFailure: nil, isGenerating: false) == nil)

        // 4) Downloading (gray)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true) == .downloading)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true, downloadFailure: nil, isGenerating: false) == .downloading)

        // 3) Generating (blue) beats downloading (gray)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: false, downloadFailure: nil, isGenerating: true) == .generating)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true, downloadFailure: nil, isGenerating: true) == .generating)

        // 2) Download failure (red) beats generating (blue) and downloading (gray)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: false, downloadFailure: "Offline.", isGenerating: true) == .downloadFailed("Offline."))
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true, downloadFailure: "Offline.", isGenerating: true) == .downloadFailed("Offline."))

        // 1) Unavailable (red) beats everything
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: false) == .unavailable)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: true) == .unavailable)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: false, downloadFailure: nil, isGenerating: true) == .unavailable)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: true, downloadFailure: "Offline.", isGenerating: true) == .unavailable)
    }

    @Test
    func `dot colors and reasons reuse existing strings and include generating`() {
        #expect(sameColor(SidebarConversationRowStatus.generating.dotColor, .systemBlue))
        #expect(sameColor(SidebarConversationRowStatus.downloading.dotColor, .systemGray))
        #expect(sameColor(SidebarConversationRowStatus.unavailable.dotColor, .systemRed))
        #expect(SidebarConversationRowStatus.generating.reason == String(localized: "Generating response"))
        #expect(SidebarConversationRowStatus.downloading.reason == String(localized: "Downloading from iCloud"))
        #expect(SidebarConversationRowStatus.unavailable.reason == String(localized: "Unable to Open Conversation"))
        for status in [SidebarConversationRowStatus.generating, .downloading, .unavailable, .downloadFailed("Offline.")] {
            for dot in ["\u{00B7}", "\u{2022}", "\u{30FB}"] {
                #expect(!status.reason.contains(dot))
            }
        }
    }

    @Test
    func `changed executing identifiers computes exact symmetric difference`() {
        #expect(ConversationSelectionView.changedExecutingIdentifiers(previous: [], current: ["a"]) == ["a"])
        #expect(ConversationSelectionView.changedExecutingIdentifiers(previous: ["a"], current: ["a", "b"]) == ["b"])
        #expect(ConversationSelectionView.changedExecutingIdentifiers(previous: ["a", "b"], current: ["b"]) == ["a"])
        #expect(ConversationSelectionView.changedExecutingIdentifiers(previous: ["a"], current: ["b"]) == ["a", "b"])
        #expect(ConversationSelectionView.changedExecutingIdentifiers(previous: ["a", "b"], current: ["a", "b"]).isEmpty)
        #expect(ConversationSelectionView.changedExecutingIdentifiers(previous: ["a", "b"], current: []) == ["a", "b"])
    }

    // MARK: - Row Rendering

    @Test
    func `rows have no subtitle and the dot color matches state without animation`() {
        let cases: [(SidebarConversationRowStatus?, UIColor?)] = [
            (nil, nil),
            (.generating, .systemBlue),
            (.downloading, .systemGray),
            (.unavailable, .systemRed),
        ]
        for (status, color) in cases {
            let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
            let conv = conversation("购买 110 日元邮票日语说法")
            cell.use(conv, status: status)

            // One line: the title is the only text in the row; nothing beneath it.
            let texts = labels(in: cell.contentView).filter { !$0.isHidden }
            #expect(texts.count == 1, "row shows only the title, no subtitle (\(texts.map(\.text)))")
            #expect(texts.first === cell.titleLabel)
            #expect(cell.titleLabel.numberOfLines == 1)
            #expect(cell.titleLabel.text == "购买 110 日元邮票日语说法")
            #expect(cell.rowStatus == status)
            // Static dot only — no breathing, blinking, or pulsing animation.
            #expect(cell.statusDot.layer.animationKeys() == nil)

            if let color {
                #expect(cell.statusDot.isHidden == false)
                #expect(sameColor(cell.statusDot.backgroundColor, color))
                #expect(cell.statusDot.layer.cornerRadius == ConversationSelectionView.Cell.statusDotSize / 2, "round dot")
                // Selecting or highlighting a row must not clear the dot's background color.
                cell.setHighlighted(true, animated: false)
                #expect(sameColor(cell.statusDot.backgroundColor, color))
                cell.setSelected(true, animated: false)
                #expect(sameColor(cell.statusDot.backgroundColor, color))
                cell.setHighlighted(false, animated: false)
                #expect(sameColor(cell.statusDot.backgroundColor, color))
                // The reason is spoken with the row, never shown beside the dot.
                #expect(cell.accessibilityValue == status?.reason)
                let tip = cell.contentView.interactions.compactMap { $0 as? UIToolTipInteraction }.first
                #expect(tip?.isEnabled == true && tip?.defaultToolTip == status?.reason)
            } else {
                #expect(cell.statusDot.isHidden == true)
                #expect(cell.accessibilityValue == nil)
                let tip = cell.contentView.interactions.compactMap { $0 as? UIToolTipInteraction }.first
                #expect(tip?.isEnabled == false)
            }
        }
    }

    @Test
    func `dot rows keep the single line height of normal rows`() {
        let normal = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        normal.use(conversation("左眼一直跳的原因"), status: nil)
        let generating = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        generating.use(conversation("正在生成的对话标题测试"), status: .generating)
        let downloading = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        downloading.use(conversation("Google Fi 打中国资费"), status: .downloading)
        let unavailable = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        unavailable.use(conversation("iOS 移植到 Switch 的可行性分析与实际体验"), status: .unavailable)

        let base = fittingHeight(normal)
        #expect(base > 0)
        #expect(abs(fittingHeight(generating) - base) < 0.5)
        #expect(abs(fittingHeight(downloading) - base) < 0.5)
        #expect(abs(fittingHeight(unavailable) - base) < 0.5)
    }

    private func layout(_ title: String, status: SidebarConversationRowStatus?) -> (title: CGRect, dot: CGRect, row: CGRect, cell: ConversationSelectionView.Cell) {
        let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        cell.use(conversation(title), status: status)
        cell.frame = CGRect(x: 0, y: 0, width: 280, height: 60)
        cell.layoutIfNeeded()
        let titleFrame = cell.titleLabel.convert(cell.titleLabel.bounds, to: cell.contentView)
        let dotFrame = cell.statusDot.convert(cell.statusDot.bounds, to: cell.contentView)
        return (titleFrame, dotFrame, cell.contentView.bounds, cell)
    }

    @Test
    func `dot is pinned to the trailing edge and the title truncates before it`() {
        let titles = ["A", "左眼一直跳的原因", String(repeating: "很长的标题", count: 20)]
        let rows = titles.map { layout($0, status: .generating) }
            + titles.map { layout($0, status: .unavailable) }
            + titles.map { layout($0, status: .downloading) }
        let maxX = rows[0].dot.maxX
        for row in rows {
            #expect(abs(row.dot.maxX - maxX) < 0.5, "same dot x on every row regardless of title length")
            #expect(row.dot.minX >= row.title.maxX, "title ends before the dot")
            #expect(abs(row.dot.midY - row.row.midY) < 1, "dot vertically centered")
            #expect(row.dot.width == ConversationSelectionView.Cell.statusDotSize)
        }
        // Fixed trailing inset inside the row.
        #expect(rows[0].row.maxX - maxX > 0)
        #expect(rows[0].cell.titleLabel.lineBreakMode == .byTruncatingTail)

        // Without a dot the title takes the full width, up to where the dot would end.
        let plain = layout(String(repeating: "很长的标题", count: 20), status: nil)
        #expect(abs(plain.title.maxX - maxX) < 0.5)
        #expect(plain.title.width > rows[2].title.width)
    }

    @Test
    func `reused row clears the dot`() {
        let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        cell.use(conversation("A"), status: .generating)
        #expect(cell.statusDot.isHidden == false)
        cell.use(conversation("B"), status: nil)
        #expect(cell.statusDot.isHidden == true)
        #expect(cell.rowStatus == nil)
        #expect(cell.accessibilityValue == nil)
    }

    // MARK: - Long-Press Reason

    @Test
    func `context menu header carries the dot reason under the title`() {
        #expect(MenuPlanner.conversationHeader(title: "Chat", statusReason: nil) == "Chat")
        #expect(MenuPlanner.conversationHeader(title: "", statusReason: nil) == nil)
        let downloadingReason = SidebarConversationRowStatus.downloading.reason
        #expect(MenuPlanner.conversationHeader(title: "Chat", statusReason: downloadingReason) == "Chat\n\(downloadingReason)")
        let generatingReason = SidebarConversationRowStatus.generating.reason
        #expect(MenuPlanner.conversationHeader(title: "Chat", statusReason: generatingReason) == "Chat\n\(generatingReason)")

        var ref = MenuConversationRef(id: "x", title: "Chat", isRunning: true)
        ref.statusReason = generatingReason
        let generatingPlan = MenuPlanner.plan(
            subject: .conversation(ref),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(generatingPlan.header == "Chat\n\(generatingReason)")
        let actions = generatingPlan.sections.flatMap { $0 }.compactMap { node -> MenuActionID? in
            if case let .item(item) = node { return item.action }
            return nil
        }
        #expect(actions.contains(.terminateConversation))

        var unavailableRef = MenuConversationRef(id: "y", title: "Chat")
        unavailableRef.statusReason = SidebarConversationRowStatus.unavailable.reason
        let unavailablePlan = MenuPlanner.plan(
            subject: .conversation(unavailableRef),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(unavailablePlan.header == "Chat\n\(SidebarConversationRowStatus.unavailable.reason)")
    }

    // MARK: - Incremental Executing Blue Dot Transitions

    @Test
    func `executing state updates only affected rows without full rebuild and supports concurrent conversations`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let convA = FlowDownTestContext.makeConversation(title: "Streaming Dot A \(UUID().uuidString.prefix(6))")
        let convB = FlowDownTestContext.makeConversation(title: "Streaming Dot B \(UUID().uuidString.prefix(6))")
        let convC = FlowDownTestContext.makeConversation(title: "Streaming Dot C \(UUID().uuidString.prefix(6))")
        defer {
            ConversationSessionManager.shared.markSessionCompleted(convA.id)
            ConversationSessionManager.shared.markSessionCompleted(convB.id)
            ConversationSessionManager.shared.markSessionCompleted(convC.id)
            ConversationManager.shared.deleteConversation(identifier: convA.id)
            ConversationManager.shared.deleteConversation(identifier: convB.id)
            ConversationManager.shared.deleteConversation(identifier: convC.id)
        }

        // Open sessionA and drain creation/open file work and index reconciliation before measuring incremental
        // updates, so background reconciliation does not fire unrelated list rebuilds mid-assertion.
        let sessionA = ConversationSessionManager.shared.session(for: convA.id)
        await sessionA.waitUntilOpen()
        await DataAreaQueue.drainAllQueues()
        if let reconciler = ConversationManager.shared.files.activeReconciler {
            await reconciler.drain()
        }

        let (window, selectionView) = await makeMountedSelectionView()
        defer { window.isHidden = true }
        // The view takes the list published when it was made a moment later: after the 50 ms above when the main thread is
        // busy. This one waits longer on the same queue, so the view's has had its turn, and what that published too.
        let isQuiet = ConvTest.Flag()
        let quiet = Publishers.CombineLatest(ConversationManager.shared.conversations, ChatSelection.shared.selection)
            .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
            .sink { _ in isQuiet.value = true }
        defer { quiet.cancel() }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { isQuiet.value }

        let pathA = try #require(selectionView.dataSource.indexPath(for: convA.id))
        let pathB = try #require(selectionView.dataSource.indexPath(for: convB.id))
        let pathC = try #require(selectionView.dataSource.indexPath(for: convC.id))
        func cell(at path: IndexPath) throws -> ConversationSelectionView.Cell {
            try #require(selectionView.tableView.cellForRow(at: path) as? ConversationSelectionView.Cell)
        }

        let baselineRebuilds = selectionView.fullRebuildCount
        var configuredIDs: [Conversation.ID] = []
        selectionView.onCellConfigured = { configuredIDs.append($0) }

        // 1) Start generating on A -> only row A reconfigures, no full rebuild, blue dot visible and static.
        ConversationSessionManager.shared.markSessionExecuting(convA.id)
        #expect(SidebarConversationRowStatus.current(for: convA.id) == .generating)
        #expect(selectionView.fullRebuildCount == baselineRebuilds)
        #expect(configuredIDs == [convA.id])
        let cellA = try cell(at: pathA)
        let cellB = try cell(at: pathB)
        let cellC = try cell(at: pathC)
        #expect(cellA.rowStatus == .generating)
        #expect(cellA.statusDot.isHidden == false)
        #expect(sameColor(cellA.statusDot.backgroundColor, .systemBlue))
        #expect(cellA.statusDot.layer.animationKeys() == nil)
        #expect(cellB.statusDot.isHidden == true)
        #expect(cellC.statusDot.isHidden == true)

        // 2) Switch selection to C and start generating on B concurrently -> A keeps blue dot, B gains blue dot,
        //    only row B reconfigures, selection on C stays intact, and no full rebuild occurs.
        selectionView.tableView.selectRow(at: pathC, animated: false, scrollPosition: .none)
        configuredIDs.removeAll()
        ConversationSessionManager.shared.markSessionExecuting(convB.id)
        #expect(selectionView.fullRebuildCount == baselineRebuilds)
        #expect(configuredIDs == [convB.id])
        #expect(selectionView.tableView.indexPathForSelectedRow == pathC)
        #expect(try cell(at: pathA).rowStatus == .generating)
        #expect(try cell(at: pathA).statusDot.isHidden == false)
        #expect(try cell(at: pathB).rowStatus == .generating)
        #expect(try cell(at: pathB).statusDot.isHidden == false)
        #expect(try cell(at: pathC).statusDot.isHidden == true)

        // Duplicate markSessionExecuting emits nothing and reconfigures zero rows.
        configuredIDs.removeAll()
        ConversationSessionManager.shared.markSessionExecuting(convB.id)
        #expect(configuredIDs.isEmpty)
        #expect(selectionView.fullRebuildCount == baselineRebuilds)

        // 3) Manual stop on A via session.cancelCurrentTask -> only row A reconfigures, A's dot disappears immediately,
        //    B's dot remains visible.
        sessionA.currentTask = Task { @MainActor [weak sessionA] in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            sessionA?.currentTask = nil
        }
        configuredIDs.removeAll()
        await withCheckedContinuation { cont in sessionA.cancelCurrentTask { cont.resume() } }
        #expect(selectionView.fullRebuildCount == baselineRebuilds)
        #expect(configuredIDs == [convA.id])
        #expect(SidebarConversationRowStatus.current(for: convA.id) == nil)
        #expect(try cell(at: pathA).rowStatus == nil)
        #expect(try cell(at: pathA).statusDot.isHidden == true)
        #expect(try cell(at: pathB).rowStatus == .generating)
        #expect(try cell(at: pathB).statusDot.isHidden == false)

        // 4) Completion on B -> only row B reconfigures and its dot disappears immediately.
        configuredIDs.removeAll()
        ConversationSessionManager.shared.markSessionCompleted(convB.id)
        #expect(selectionView.fullRebuildCount == baselineRebuilds)
        #expect(configuredIDs == [convB.id])
        #expect(try cell(at: pathB).rowStatus == nil)
        #expect(try cell(at: pathB).statusDot.isHidden == true)

        // 5) Executing change while a context menu is open is deferred and flushed incrementally on close.
        let config = try #require(
            selectionView.tableView(selectionView.tableView, contextMenuConfigurationForRowAt: pathA, point: .zero),
        )
        selectionView.tableView(selectionView.tableView, willDisplayContextMenu: config, animator: nil)
        configuredIDs.removeAll()
        ConversationSessionManager.shared.markSessionExecuting(convA.id)
        #expect(configuredIDs.isEmpty)
        selectionView.tableView(selectionView.tableView, willEndContextMenuInteraction: config, animator: nil)
        #expect(selectionView.fullRebuildCount == baselineRebuilds)
        #expect(configuredIDs == [convA.id])
        #expect(try cell(at: pathA).rowStatus == .generating)
    }

    @Test
    func `errored send clears generating blue dot immediately without full list rebuild`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let model = CloudModel(
            deviceId: Storage.deviceId,
            model_identifier: "gpt-4.1",
            endpoint: "https://example.invalid/v1/chat/completions",
            token: "test-token",
            bodyFields: "",
            context: .medium_64k,
            capabilities: [],
            response_format: .chatCompletions,
        )
        ModelManager.shared.insertCloudModel(model)
        defer { ModelManager.shared.removeCloudModel(identifier: model.id) }

        try await ConvTest.withSession(
            title: "Streaming Error \(UUID().uuidString.prefix(6))",
            modelID: model.id,
            shouldAutoRename: false,
            setChatModel: true,
        ) { conversation, session in
            let other = FlowDownTestContext.makeConversation(title: "Streaming Idle \(UUID().uuidString.prefix(6))")
            defer { ConversationManager.shared.deleteConversation(identifier: other.id) }

            let (window, selectionView) = await makeMountedSelectionView()
            defer { window.isHidden = true }

            let pathTarget = try #require(selectionView.dataSource.indexPath(for: conversation.id))
            let pathOther = try #require(selectionView.dataSource.indexPath(for: other.id))

            let started = ConvTest.Flag()
            let shouldFail = ConvTest.Flag()
            let finished = ConvTest.Flag()

            let originalRunAgent = FDConvSession.runAgent
            FDConvSession.runAgent = { _ in
                started.value = true
                try await ConvTest.waitUntil(timeout: .seconds(5)) { shouldFail.value }
                throw SimulatedSendFailure()
            }
            defer { FDConvSession.runAgent = originalRunAgent }

            session.doInfere(modelID: model.id, inputObject: .init(text: "Trigger error")) {
                finished.value = true
            }
            try await ConvTest.waitUntil(timeout: .seconds(5)) { started.value }

            #expect(ConversationSessionManager.shared.isSessionExecuting(conversation.id))
            #expect(SidebarConversationRowStatus.current(for: conversation.id) == .generating)
            let runningCell = try #require(selectionView.tableView.cellForRow(at: pathTarget) as? ConversationSelectionView.Cell)
            let idleCell = try #require(selectionView.tableView.cellForRow(at: pathOther) as? ConversationSelectionView.Cell)
            #expect(runningCell.rowStatus == .generating)
            #expect(runningCell.statusDot.isHidden == false)
            #expect(sameColor(runningCell.statusDot.backgroundColor, .systemBlue))
            #expect(idleCell.statusDot.isHidden == true)

            // Let the agent throw and verify the blue dot clears immediately.
            var configuredIDs: [Conversation.ID] = []
            selectionView.onCellConfigured = { configuredIDs.append($0) }
            shouldFail.value = true
            try await ConvTest.waitUntil(timeout: .seconds(5)) { finished.value }

            #expect(!ConversationSessionManager.shared.isSessionExecuting(conversation.id))
            #expect(SidebarConversationRowStatus.current(for: conversation.id) == nil)
            #expect(configuredIDs.contains(conversation.id))
            let stoppedCell = try #require(selectionView.tableView.cellForRow(at: pathTarget) as? ConversationSelectionView.Cell)
            #expect(stoppedCell.rowStatus == nil)
            #expect(stoppedCell.statusDot.isHidden == true)
        }
    }

    // MARK: - List Never Blanks While Rebuilding

    @Test
    func `rows already shown are held while the list is being rebuilt`() {
        #expect(ConversationSelectionView.listRefresh(isBusy: true, displayedCount: 12) == .holdRows)
        #expect(ConversationSelectionView.listRefresh(isBusy: true, displayedCount: 0) == .showLoading)
        #expect(ConversationSelectionView.listRefresh(isBusy: false, displayedCount: 12) == .apply)
        #expect(ConversationSelectionView.listRefresh(isBusy: false, displayedCount: 0) == .apply)
    }
}
