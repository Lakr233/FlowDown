@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import Litext
import Testing
import UIKit

struct MessageContextMenuPreviewLayoutTests {
    @Test
    func shortMessagesLiftWholeAndTallOnesAreCappedWithAFade() {
        let short = MessageContextMenuPreview.shownHeight(for: 80, maximumHeight: 350)
        #expect(short.height == 80 && short.fadeHeight == 0)
        let exact = MessageContextMenuPreview.shownHeight(for: 350, maximumHeight: 350)
        #expect(exact.height == 350 && exact.fadeHeight == 0)
        let tall = MessageContextMenuPreview.shownHeight(for: 12000, maximumHeight: 350)
        #expect(tall.height == 350 && tall.fadeHeight == MessageContextMenuPreview.maximumFadeHeight)
        let cramped = MessageContextMenuPreview.shownHeight(for: 12000, maximumHeight: 120)
        #expect(cramped.height == 120 && cramped.fadeHeight == 42)
    }

    @Test
    func capLeavesRoomForTheMenu() {
        #expect(MessageContextMenuPreview.maximumHeight(forAvailableHeight: 778) == 350)
        #expect(MessageContextMenuPreview.maximumHeight(forAvailableHeight: 988) == 444)
        #expect(MessageContextMenuPreview.maximumHeight(forAvailableHeight: 200) == MessageContextMenuPreview.minimumHeight)
    }

    @Test
    func previewLiftsFromTheMessageTopOrWhatIsVisibleOfIt() {
        // Top on screen: lift in place.
        #expect(MessageContextMenuPreview.top(ofHeight: 300, showing: 100 ... 3000, visibleFrom: 0) == 100)
        // Top scrolled away: lift from the top of the visible part.
        #expect(MessageContextMenuPreview.top(ofHeight: 300, showing: -2000 ... 3000, visibleFrom: 50) == 50)
        // Never past the end of the message.
        #expect(MessageContextMenuPreview.top(ofHeight: 300, showing: -2000 ... 200, visibleFrom: 50) == -100)
        // A message that fits always lifts in place, even partly under the bars.
        #expect(MessageContextMenuPreview.top(ofHeight: 80, showing: -40 ... 40, visibleFrom: 0) == -40)
    }
}

@Suite(.serialized)
@MainActor
struct MessageContextMenuPreviewTests {
    private func withRow<Row: MessageListRowView>(
        _: Row.Type, size: CGSize = CGSize(width: 600, height: 800), landOnEnd: Bool = false,
        _ fill: @MainActor (ConversationSession) -> Void, _ body: @MainActor (Row, MessageListView, UIWindow) throws -> Void,
    ) async throws {
        try await withTemporarySession { session in
            fill(session)
            let entries = session.nonHintEntries()
            try withWindow(size: size) { window, _ in
                let list = MessageListView()
                list.frame = window.bounds
                window.addSubview(list)
                list.layoutIfNeeded()
                list.listView.apply(entries)
                if landOnEnd { list.listView.landOnEnd() }
                list.layoutIfNeeded()
                list.listView.layoutIfNeeded()
                let rows = entries.compactMap { list.listView.rowView(for: $0.id) as? Row }
                let row = try #require(rows.first)
                row.layoutIfNeeded()
                try body(row, list, window)
            }
        }
    }

    private func image(of preview: UITargetedPreview) throws -> UIImage {
        let images = preview.view.subviews.compactMap { ($0 as? UIImageView)?.image }
        return try #require(images.first)
    }

    private func inkedRows(_ image: UIImage, in band: Range<CGFloat>) throws -> Int {
        let cg = try #require(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        try #require(drawn)
        let rows = Int(band.lowerBound * image.scale) ..< min(cg.height, Int(band.upperBound * image.scale))
        return rows.count { row in stride(from: row * cg.width * 4 + 3, to: (row + 1) * cg.width * 4, by: 4).contains { pixels[$0] > 0 } }
    }

    @Test
    func ownShortMessageLiftsJustTheBubbleAtItsSize() async throws {
        try await withRow(UserMessageView.self, { $0.addUser("Fireworks on screen, please.") }) { row, _, _ in
            let shape = row.contextMenuPreviewShape(showingAtMost: 1000)
            #expect(shape.padding == 0 && shape.rect.width < row.contentView.bounds.width / 2 && shape.rect.height > 0)
            let preview = try #require(row.makeContextMenuPreview())
            #expect(preview.size == shape.rect.size && preview.view.layer.mask == nil)
            #expect(preview.target.container === row.contentView && preview.target.center == CGPoint(x: shape.rect.midX, y: shape.rect.midY))
            let path = try #require(preview.parameters.visiblePath).bounds
            #expect(abs(path.width - shape.rect.width) < 0.5 && abs(path.height - shape.rect.height) < 0.5)

        }
    }

    @Test
    func rowHidesOnlyWhileTheMenuIsUp() async throws {
        try await withRow(UserMessageView.self, { $0.addUser("Fireworks on screen, please.") }) { row, _, window in
            let interaction = try #require(row.contentView.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
            let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)
            let lifted = try #require(row.contextMenuInteraction(interaction, configuration: configuration, highlightPreviewForItemWithIdentifier: "row" as NSString))
            // The lift itself leaves the row in place.
            #expect(row.contentView.alpha == 1)
            window.addSubview(lifted.view)
            row.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
            #expect(row.contentView.alpha == 0)
            #expect(row.contextMenuInteraction(interaction, configuration: configuration, dismissalPreviewForItemWithIdentifier: "row" as NSString) === lifted)
            row.contextMenuInteraction(interaction, willEndFor: configuration, animator: nil)
            #expect(row.contentView.alpha == 1)
            lifted.view.removeFromSuperview()
        }
    }

    @Test
    func ownLongMessageShowsOnlyItsTopFadingOut() async throws {
        let text = String(repeating: "A long message that keeps going for several screens. ", count: 300)
        try await withRow(UserMessageView.self, { $0.addUser(text) }) { row, _, window in
            let cap = MessageContextMenuPreview.maximumHeight(forAvailableHeight: window.bounds.inset(by: window.safeAreaInsets).height)
            let shape = row.contextMenuPreviewShape(showingAtMost: cap)
            #expect(shape.rect.height > cap * 3)
            let preview = try #require(row.makeContextMenuPreview())
            #expect(preview.size == CGSize(width: shape.rect.width, height: cap))
            #expect(preview.view.layer.mask is CAGradientLayer && preview.parameters.shadowPath != nil)
            #expect(try inkedRows(image(of: preview), in: 0 ..< 60) > 10)
        }
    }

    @Test
    func modelReplyLiftsAsWideAsItsTextOnAPaddedBacking() async throws {
        try await withRow(AiMessageView.self, { $0.addAssistant("Done.") }) { row, _, _ in
            let shape = row.contextMenuPreviewShape(showingAtMost: 1000)
            #expect(shape.padding == MessageContextMenuPreview.contentPadding)
            #expect(shape.rect.width > 10 && shape.rect.width < row.contentView.bounds.width / 2)
            let preview = try #require(row.makeContextMenuPreview())
            #expect(preview.size == shape.rect.insetBy(dx: -shape.padding, dy: -shape.padding).size)
        }
    }

    @Test
    func longTiledReplyScrolledPastItsTopStillDrawsItsOpening() async throws {
        let reply = (0 ..< 60).map { "Paragraph \($0) of a reply that runs on, with enough words to wrap onto several lines at this width." }.joined(separator: "\n\n")
        let setting = ChatMarkdownView.tiledDrawing
        defer { ChatMarkdownView.tiledDrawing = setting }
        ChatMarkdownView.tiledDrawing = .init(threshold: 600)
        try await withRow(AiMessageView.self, landOnEnd: true, { $0.addAssistant(reply) }) { row, list, window in
            let cap = MessageContextMenuPreview.maximumHeight(forAvailableHeight: window.bounds.inset(by: window.safeAreaInsets).height)
            let visibleTop = row.contentView.convert(list.listView.bounds, from: list.listView).minY
            #expect(visibleTop > 2000)
            let shape = row.contextMenuPreviewShape(showingAtMost: cap)
            #expect(abs(shape.rect.width - row.contentView.bounds.width) < 40)
            let preview = try #require(row.makeContextMenuPreview())
            #expect(preview.size.height == cap && preview.view.layer.mask != nil)
            // Lifted from what is on screen, showing the reply's opening.
            #expect(abs(preview.target.center.y - cap / 2 - visibleTop) < 1)
            #expect(try inkedRows(image(of: preview), in: MessageContextMenuPreview.contentPadding ..< 60) > 10)
        }
    }
}
