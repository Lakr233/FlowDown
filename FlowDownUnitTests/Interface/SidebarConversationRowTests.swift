@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

/// Sidebar conversation rows: one line (icon + title), state shown only as a small dot after the title.
@Suite(.serialized)
@MainActor
struct SidebarConversationRowTests {
    private static let light = UITraitCollection(userInterfaceStyle: .light)
    private static let dark = UITraitCollection(userInterfaceStyle: .dark)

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

    // MARK: - Pure State

    @Test
    func `status resolves unreadable before downloading and normal to no dot`() {
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: false) == nil)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: false, isDownloading: true) == .downloading)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: false) == .unavailable)
        #expect(SidebarConversationRowStatus.resolve(isUnavailable: true, isDownloading: true) == .unavailable)
    }

    @Test
    func `dot colors and reasons reuse existing strings`() {
        #expect(sameColor(SidebarConversationRowStatus.downloading.dotColor, .systemGray))
        #expect(sameColor(SidebarConversationRowStatus.unavailable.dotColor, .systemRed))
        #expect(SidebarConversationRowStatus.downloading.reason == String(localized: "Downloading from iCloud"))
        #expect(SidebarConversationRowStatus.unavailable.reason == String(localized: "Unable to Open Conversation"))
        for status in [SidebarConversationRowStatus.downloading, .unavailable] {
            for dot in ["\u{00B7}", "\u{2022}", "\u{30FB}"] {
                #expect(!status.reason.contains(dot))
            }
        }
    }

    // MARK: - Row Rendering

    @Test
    func `rows have no subtitle and the dot color matches state`() {
        let cases: [(SidebarConversationRowStatus?, UIColor?)] = [
            (nil, nil),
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

            if let color {
                #expect(cell.statusDot.isHidden == false)
                #expect(sameColor(cell.statusDot.backgroundColor, color))
                #expect(cell.statusDot.layer.cornerRadius == ConversationSelectionView.Cell.statusDotSize / 2, "round dot")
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
        let downloading = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        downloading.use(conversation("Google Fi 打中国资费"), status: .downloading)
        let unavailable = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        unavailable.use(conversation("iOS 移植到 Switch 的可行性分析与实际体验"), status: .unavailable)

        let base = fittingHeight(normal)
        #expect(base > 0)
        #expect(abs(fittingHeight(downloading) - base) < 0.5)
        #expect(abs(fittingHeight(unavailable) - base) < 0.5)
    }

    @Test
    func `dot sits right of the title and stays visible when the title truncates`() {
        let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        cell.use(conversation(String(repeating: "很长的标题", count: 20)), status: .unavailable)
        cell.frame = CGRect(x: 0, y: 0, width: 280, height: 60)
        cell.layoutIfNeeded()
        let title = cell.titleLabel.convert(cell.titleLabel.bounds, to: cell.contentView)
        let dot = cell.statusDot.convert(cell.statusDot.bounds, to: cell.contentView)
        #expect(dot.minX >= title.maxX)
        #expect(dot.maxX <= cell.contentView.bounds.maxX)
        #expect(abs(dot.midY - title.midY) < 1)
        #expect(dot.width == ConversationSelectionView.Cell.statusDotSize)
    }

    @Test
    func `reused row clears the dot`() {
        let cell = ConversationSelectionView.Cell(style: .default, reuseIdentifier: "Cell")
        cell.use(conversation("A"), status: .unavailable)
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
        let reason = SidebarConversationRowStatus.downloading.reason
        #expect(MenuPlanner.conversationHeader(title: "Chat", statusReason: reason) == "Chat\n\(reason)")

        var ref = MenuConversationRef(id: "x", title: "Chat")
        ref.statusReason = SidebarConversationRowStatus.unavailable.reason
        let plan = MenuPlanner.plan(
            subject: .conversation(ref),
            place: MenuPlace(screen: .sidebarRow),
            surface: .contextMenu,
            facts: MenuFacts(),
        )
        #expect(plan.header == "Chat\n\(SidebarConversationRowStatus.unavailable.reason)")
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
