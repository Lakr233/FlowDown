@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import Litext
import Testing
import UIKit

struct MessageContextMenuPreviewLayoutTests {
    /// Lines 20pt tall every 24pt, from `top` down to `bottom`.
    private func lines(from top: CGFloat = 0, to bottom: CGFloat, height: CGFloat = 20, step: CGFloat = 24) -> [ClosedRange<CGFloat>] {
        stride(from: top, to: bottom, by: step).map { $0 ... min(bottom, $0 + height) }
    }

    @Test
    func contentThatFitsShowsWholeWithoutAnEllipsis() {
        let short = MessageContextMenuPreview.layout(contentHeight: 80, padding: 12, lines: lines(to: 80), maximumHeight: 350)
        #expect(short == .init(shownHeight: 80, isCut: false, height: 104))
        let exact = MessageContextMenuPreview.layout(contentHeight: 326, padding: 12, lines: lines(to: 326), maximumHeight: 350)
        #expect(exact == .init(shownHeight: 326, isCut: false, height: 350))
        let bubble = MessageContextMenuPreview.layout(contentHeight: 350, padding: 0, lines: lines(from: 12, to: 338), bubble: 0 ... 350, maximumHeight: 350)
        #expect(bubble == .init(shownHeight: 350, isCut: false, height: 350))
    }

    @Test
    func tallContentIsCutUnderItsLastWholeLineAndClosedByTheEllipsisRow() {
        let text = lines(to: 12000)
        let layout = MessageContextMenuPreview.layout(contentHeight: 12000, padding: 12, lines: text, maximumHeight: 360)
        // Room for 318pt of content; the line at 312...332 does not fit, so the cut is just under the one above it.
        #expect(layout.isCut && layout.shownHeight == 308 + MessageContextMenuPreview.lineOverhang)
        #expect(layout.height == 12 + layout.shownHeight + MessageContextMenuPreview.ellipsisRowHeight && layout.height <= 360)
        #expect(!text.contains { $0.lowerBound < layout.shownHeight && layout.shownHeight < $0.upperBound })
        // The cut never ends a card on a half line, whatever room the window leaves.
        for maximum in stride(from: CGFloat(120), through: 900, by: 7) {
            let cut = MessageContextMenuPreview.layout(contentHeight: 12000, padding: 12, lines: text, maximumHeight: maximum)
            #expect(cut.isCut && cut.height <= maximum && cut.shownHeight > 0)
            #expect(!text.contains { $0.lowerBound < cut.shownHeight && cut.shownHeight < $0.upperBound }, "cut through a line at \(cut.shownHeight) for \(maximum)")
        }
    }

    @Test
    func aBubbleCutShortClosesUnderTheEllipsisInsideTheCardPadding() {
        // Own message alone: the card is the bubble, which closes right under the ellipsis.
        let alone = MessageContextMenuPreview.layout(contentHeight: 5000, padding: 0, lines: lines(from: 12, to: 4988), bubble: 0 ... 5000, maximumHeight: 350)
        #expect(alone.isCut && alone.height == alone.shownHeight + MessageContextMenuPreview.ellipsisRowHeight && alone.height <= 350)
        // Under a photo: the bubble closes under the ellipsis and the card keeps its padding below it.
        let photo: ClosedRange<CGFloat> = 0 ... 120
        let underPhoto = MessageContextMenuPreview.layout(
            contentHeight: 5000, padding: 12, lines: lines(from: 148, to: 4988), blocks: [photo], bubble: 136 ... 5000, maximumHeight: 350,
        )
        #expect(underPhoto.isCut && underPhoto.shownHeight > photo.upperBound && underPhoto.height <= 350)
        #expect(underPhoto.height == 12 + underPhoto.shownHeight + MessageContextMenuPreview.ellipsisRowHeight + 12)
    }

    @Test
    func blocksAreSteppedOverUnlessTooTallThenCutBetweenTheirOwnLines() {
        // A photo starting low in the room is left out whole.
        let low = MessageContextMenuPreview.cut(within: 300, lines: lines(to: 240), blocks: [250 ... 700])
        #expect(low == 236 + MessageContextMenuPreview.lineOverhang)
        // A code block filling most of the room is cut through, between its own lines.
        let code = MessageContextMenuPreview.cut(within: 300, lines: lines(from: 0, to: 40) + lines(from: 70, to: 900), blocks: [60 ... 910])
        #expect(code == 286)
        // A huge photo with no lines in it is cut at the room.
        #expect(MessageContextMenuPreview.cut(within: 300, lines: [], blocks: [0 ... 900]) == 300)
    }

    @Test
    func capLeavesRoomForTheMenu() {
        #expect(MessageContextMenuPreview.maximumHeight(forAvailableHeight: 778) == 350)
        #expect(MessageContextMenuPreview.maximumHeight(forAvailableHeight: 988) == 444)
        #expect(MessageContextMenuPreview.maximumHeight(forAvailableHeight: 200) == MessageContextMenuPreview.minimumHeight)
    }

    @Test
    func cardLiftsFromTheMessageTopOrWhatIsVisibleOfIt() {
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

    private func card(of preview: UITargetedPreview) throws -> MessagePreviewCardView {
        try #require(preview.view as? MessagePreviewCardView)
    }

    private static let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)

    private func interaction(of row: MessageListRowView) throws -> UIContextMenuInteraction {
        try #require(row.contentView.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
    }

    /// Lifts the row's card as UIKit does: asks for it, which puts it on the row, in the row's window.
    private func lift(_ row: MessageListRowView, in window: UIWindow) throws -> UITargetedPreview {
        let lifted = try #require(row.contextMenuInteraction(interaction(of: row), configuration: Self.configuration, highlightPreviewForItemWithIdentifier: "row" as NSString))
        #expect(lifted.view.superview === row && lifted.view.window === window)
        return lifted
    }

    /// Where the card starts and lands, in the row's `contentView` coordinates.
    private func frame(of preview: UITargetedPreview, in row: MessageListRowView) -> CGRect {
        let center = row.contentView.convert(preview.target.center, from: preview.target.container)
        return CGRect(x: center.x - preview.size.width / 2, y: center.y - preview.size.height / 2, width: preview.size.width, height: preview.size.height)
    }

    /// Whether the row's mask cuts its content away at `point`, in `contentView` coordinates.
    private func isCutAway(_ row: MessageListRowView, at point: CGPoint) throws -> Bool {
        guard let mask = row.contentView.layer.mask else { return false }
        let shape = try #require(mask as? CAShapeLayer)
        let path = try #require(shape.path)
        return !path.contains(CGPoint(x: point.x - shape.frame.minX, y: point.y - shape.frame.minY), using: shape.fillRule == .evenOdd ? .evenOdd : .winding)
    }

    private func cap(in window: UIWindow) -> CGFloat {
        MessageContextMenuPreview.maximumHeight(forAvailableHeight: window.bounds.inset(by: window.safeAreaInsets).height)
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

    /// Opaque all over: a solid background, no mask anywhere, and the preview's own backing solid too.
    private func expectSolid(_ preview: UITargetedPreview) throws {
        let card = try card(of: preview)
        var alpha: CGFloat = 0
        try #require(card.backgroundColor).getRed(nil, green: nil, blue: nil, alpha: &alpha)
        #expect(alpha == 1)
        var backing: CGFloat = 0
        try #require(preview.parameters.backgroundColor).getRed(nil, green: nil, blue: nil, alpha: &backing)
        #expect(backing == 1)
        var masked = card.layer.mask != nil
        card.walkDescendants { view in
            masked = masked || view.layer.mask != nil
            return masked
        }
        #expect(!masked)
        let path = try #require(preview.parameters.visiblePath).bounds
        #expect(abs(path.width - card.bounds.width) < 0.5 && abs(path.height - card.bounds.height) < 0.5)
    }

    @Test
    func ownShortMessageLiftsAsTheBubbleOnASolidCard() async throws {
        try await withRow(UserMessageView.self, { $0.addUser("Fireworks on screen, please.") }) { row, _, _ in
            let content = row.contextMenuPreviewContent(showingAtMost: 1000)
            let bubble = try #require(content.bubble)
            #expect(content.padding == 0 && content.rect == bubble && bubble.width < row.contentView.bounds.width / 2)
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            let card = try card(of: preview)
            #expect(preview.size == bubble.size && !card.layout.isCut && !card.showsEllipsis)
            #expect(preview.target.container === row.contentView && preview.target.center == CGPoint(x: bubble.midX, y: bubble.midY))
            // The bubble is drawn on the card, under the text.
            let drawn = try #require(card.subviews.first { $0 is MessageAccentGradientView })
            #expect(drawn.frame == card.bounds)
            #expect(try inkedRows(card.image, in: 0 ..< card.bounds.height) > 4)
        }
    }

    private static func addPhoto(to session: ConversationSession, pixels: CGSize, caption: String) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: pixels, format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: pixels))
        }.pngData() ?? Data()
        let message = session.addUser(caption)
        session.addAttachments([.init(type: .image, name: "photo.png", previewImage: data, imageRepresentation: data, textRepresentation: "", storageSuffix: UUID().uuidString)], to: message)
    }

    private func descendants<View: UIView>(of view: UIView, _: View.Type) -> [View] {
        view.subviews.flatMap { subview in [subview as? View].compactMap { $0 } + descendants(of: subview, View.self) }
    }

    private func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.minX - b.minX, a.minY - b.minY, a.width - b.width, a.height - b.height].allSatisfy { abs($0) < 0.5 }
    }

    @Test(arguments: [
        (CGSize(width: 1200, height: 800), "Look at this."),
        (CGSize(width: 240, height: 240), "A caption that runs much wider than the small photo above it."),
    ])
    func ownMessageWithAPhotoLiftsPhotoAndBubbleOnOneSolidCard(sample: (pixels: CGSize, caption: String)) async throws {
        try await withRow(UserMessageView.self, { Self.addPhoto(to: $0, pixels: sample.pixels, caption: sample.caption) }) { row, _, _ in
            let content = row.contextMenuPreviewContent(showingAtMost: 1000)
            let grid = try #require(descendants(of: row.contentView, MessageImageGrid.self).first)
            let photo = grid.convert(grid.bounds, to: row.contentView)
            let bubble = try #require(content.bubble)
            #expect(photo.maxY < bubble.minY && isClose(content.rect, photo.union(bubble)))
            #expect(content.padding == MessageContextMenuPreview.contentPadding && content.blocks.count == 1)

            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            let card = try card(of: preview)
            let region = content.rect.insetBy(dx: -content.padding, dy: -content.padding)
            #expect(preview.size == region.size && !card.showsEllipsis)
            // One card under both: the bubble sits where it does in the row, the photo above it, nothing cut out between.
            let drawn = try #require(card.subviews.first { $0 is MessageAccentGradientView })
            #expect(isClose(drawn.frame, bubble.offsetBy(dx: -region.minX, dy: -region.minY)))
            let gap = CGPoint(x: bubble.midX - region.minX, y: (photo.maxY + bubble.minY) / 2 - region.minY)
            #expect(try #require(preview.parameters.visiblePath).contains(gap))
        }
    }

    @Test
    func rowHidesUnderTheCardWhileTheMenuIsUpAndComesBackOnceItHasLanded() async throws {
        let text = String(repeating: "A long message that keeps going for several screens. ", count: 300)
        try await withRow(UserMessageView.self, { $0.addUser(text) }) { row, _, window in
            let interaction = try interaction(of: row)
            let made = try #require(row.makeContextMenuPreview())
            let lifted = try lift(row, in: window)
            defer { lifted.view.removeFromSuperview() }
            let card = frame(of: lifted, in: row)
            let under = CGPoint(x: card.midX, y: card.midY)
            let belowTheCut = CGPoint(x: card.midX, y: card.maxY + 40)
            #expect(try self.card(of: lifted).layout.isCut && row.contentView.bounds.contains(belowTheCut))
            // The card is lifted from the row itself, sitting exactly over the part of the message it shows, so UIKit
            // lifts it in place and the spot is never left empty while UIKit hands it to the menu.
            #expect(isClose(card, frame(of: made, in: row)) && isClose(row.contentView.convert(lifted.view.frame, from: row), card))
            #expect(row.subviews.last === lifted.view && lifted.view.alpha == 1 && !lifted.view.isHidden)
            // Pressed in, the card sits exactly over the row, which is left as it is.
            #expect(row.contentView.alpha == 1 && row.contentView.layer.mask == nil)

            // As the menu comes up, the part under the card goes at once and the rest fades out with the lift.
            let presenting = FakeMenuAnimator()
            row.contextMenuInteraction(interaction, willDisplayMenuFor: Self.configuration, animator: presenting)
            #expect(try row.contentView.alpha == 1 && isCutAway(row, at: under) && !isCutAway(row, at: belowTheCut))
            presenting.runAnimations()
            presenting.complete()
            #expect(row.contentView.alpha == 0 && !row.contentView.isHidden)

            // Flying back, the lines under the ellipsis return and the rest fades in around where the card lands. The
            // card lands on a still of itself put on the row, over the part it hides, which stays hidden until the
            // dismiss is done; then the still goes and the row is back exactly as it was.
            let dismissing = FakeMenuAnimator()
            row.contextMenuInteraction(interaction, willEndFor: Self.configuration, animator: dismissing)
            let landing = try #require(row.contextMenuInteraction(interaction, configuration: Self.configuration, dismissalPreviewForItemWithIdentifier: "row" as NSString))
            let still = landing.view
            #expect(landing !== lifted && still.superview === row && still.window === window && still.alpha == 1 && !still.isHidden)
            #expect(isClose(row.contentView.convert(still.frame, from: row), card))
            #expect(try self.card(of: lifted).showsEllipsis)
            dismissing.runAnimations()
            #expect(try row.contentView.alpha == 1 && isCutAway(row, at: under) && !isCutAway(row, at: belowTheCut))
            #expect(try !self.card(of: lifted).showsEllipsis && still.superview === row && lifted.view.superview === row)
            dismissing.complete()
            #expect(row.contentView.alpha == 1 && row.contentView.layer.mask == nil && !row.contentView.isHidden)
            #expect(still.superview == nil && lifted.view.superview == nil)
        }
    }

    @Test
    func rowComesBackHoweverTheMenuEnds() async throws {
        try await withRow(UserMessageView.self, { $0.addUser("Fireworks on screen, please.") }) { row, list, window in
            let interaction = try interaction(of: row)
            var cards: [UIView] = []
            var stills: [UIView] = []
            defer { cards.forEach { $0.removeFromSuperview() } }
            let hide = {
                let lifted = try self.lift(row, in: window)
                cards.append(lifted.view)
                row.contextMenuInteraction(interaction, willDisplayMenuFor: Self.configuration, animator: nil)
                #expect(row.contentView.alpha == 0 && row.contentView.layer.mask != nil)
            }
            /// Asks for the preview the card lands on, as UIKit does when the menu goes.
            let land = { () -> UITargetedPreview? in
                let landing = row.contextMenuInteraction(interaction, configuration: Self.configuration, dismissalPreviewForItemWithIdentifier: "row" as NSString)
                if let still = landing?.view, still.superview === row { stills.append(still) }
                return landing
            }
            let isShown = { row.contentView.alpha == 1 && row.contentView.layer.mask == nil && stills.allSatisfy { $0.superview == nil } }

            try hide()
            row.contextMenuInteraction(interaction, willEndFor: Self.configuration, animator: nil)
            #expect(isShown() && land() == nil && cards[0].superview == nil, "ended without an animation")

            // A quick second long press: the first card landing late does not bring the row back under the second,
            // and its still does not linger under the second card. Each card goes when its own menu has gone.
            try hide()
            let dismissing = FakeMenuAnimator()
            row.contextMenuInteraction(interaction, willEndFor: Self.configuration, animator: dismissing)
            let first = try #require(land()).view
            try hide()
            #expect(first.superview == nil && cards[1].superview === row && cards[2].superview === row)
            dismissing.runAnimations()
            dismissing.complete()
            #expect(row.contentView.alpha == 0 && row.contentView.layer.mask != nil)
            #expect(cards[1].superview == nil && cards[2].superview === row && cards[2].alpha == 1)
            row.contextMenuInteraction(interaction, willEndFor: Self.configuration, animator: nil)
            #expect(isShown() && cards[2].superview == nil, "second menu ended")

            try hide()
            _ = try #require(land())
            row.sceneDidEnterBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: window.windowScene))
            #expect(isShown() && cards[3].superview == nil, "app went to the background")

            // Reused or taken off screen while the menu is up, the row leaves the menu's card in the window, in the
            // same place, for UIKit to keep drawing from until the menu has gone.
            let handedToWindow = { (card: UIView, frame: CGRect) in card.superview === window && self.isClose(card.frame, frame) }
            try hide()
            _ = try #require(land())
            let reused = cards[4].convert(cards[4].bounds, to: window)
            row.prepareForReuse()
            #expect(isShown() && handedToWindow(cards[4], reused), "reused for another message")
            row.contextMenuInteraction(interaction, willEndFor: Self.configuration, animator: nil)
            #expect(cards[4].superview == nil)

            // A press that never became a menu leaves nothing behind.
            let pressed = try lift(row, in: window).view
            let pressedAgain = try lift(row, in: window).view
            #expect(pressed.superview == nil && pressedAgain.superview === row)
            row.prepareForReuse()
            #expect(pressedAgain.superview == nil)

            try hide()
            _ = try #require(land())
            let offScreen = cards[5].convert(cards[5].bounds, to: window)
            list.removeFromSuperview()
            #expect(row.window == nil && isShown() && handedToWindow(cards[5], offScreen), "taken off screen")
            let ending = FakeMenuAnimator()
            row.contextMenuInteraction(interaction, willEndFor: Self.configuration, animator: ending)
            ending.runAnimations()
            #expect(cards[5].alpha == 0)
            ending.complete()
            #expect(cards[5].superview == nil)
        }
    }

    @Test
    func ownLongMessageIsCutBetweenLinesAndEndsInAnEllipsis() async throws {
        let text = String(repeating: "A long message that keeps going for several screens. ", count: 300)
        try await withRow(UserMessageView.self, { $0.addUser(text) }) { row, _, window in
            let cap = cap(in: window)
            let content = row.contextMenuPreviewContent(showingAtMost: cap)
            #expect(content.rect.height > cap * 3 && content.lines.count > 20)
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            let card = try card(of: preview)
            #expect(card.layout.isCut && card.showsEllipsis && preview.size.width == content.rect.width && preview.size.height <= cap)
            let cut = content.rect.minY + card.layout.shownHeight
            #expect(!content.lines.contains { $0.lowerBound < cut && cut < $0.upperBound })
            // The ellipsis starts where the text does, under the last line shown, and the bubble closes under it.
            let ellipsis = try #require(card.ellipsisView)
            #expect(abs(ellipsis.frame.minX - UserMessageView.textPadding) < 0.5 && ellipsis.frame.minY > card.layout.shownHeight)
            let drawn = try #require(card.subviews.first { $0 is MessageAccentGradientView })
            #expect(drawn.frame == card.bounds)
            #expect(try inkedRows(card.image, in: 0 ..< 60) > 10)
            // Settling back, the lines under the ellipsis return so the card lands on the row as it looks.
            card.revealContinuation()
            #expect(!card.showsEllipsis)
        }
    }

    @Test
    func modelReplyLiftsAsWideAsItsTextOnAPaddedCard() async throws {
        try await withRow(AiMessageView.self, { $0.addAssistant("Done.") }) { row, _, _ in
            let content = row.contextMenuPreviewContent(showingAtMost: 1000)
            #expect(content.padding == MessageContextMenuPreview.contentPadding && content.bubble == nil)
            #expect(content.rect.width > 10 && content.rect.width < row.contentView.bounds.width / 2)
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            #expect(preview.size == content.rect.insetBy(dx: -content.padding, dy: -content.padding).size)
            #expect(try !card(of: preview).showsEllipsis)
        }
    }

    @Test
    func modelReplyWithCodeIsNeverCutThroughALine() async throws {
        let code = (0 ..< 80).map { "let value\($0) = \($0) * 2" }.joined(separator: "\n")
        let reply = "An opening paragraph before the code.\n\n```swift\n\(code)\n```\n\nA closing paragraph."
        try await withRow(AiMessageView.self, { $0.addAssistant(reply) }) { row, _, window in
            let cap = cap(in: window)
            let content = row.contextMenuPreviewContent(showingAtMost: cap)
            #expect(!content.blocks.isEmpty && content.lines.count > 10)
            let preview = try #require(row.makeContextMenuPreview())
            let card = try card(of: preview)
            #expect(card.layout.isCut && card.showsEllipsis && preview.size.height <= cap)
            let cut = content.rect.minY + card.layout.shownHeight
            #expect(!content.lines.contains { $0.lowerBound < cut && cut < $0.upperBound })
        }
    }

    @Test
    func longTiledReplyScrolledPastItsTopStillDrawsItsOpening() async throws {
        let reply = (0 ..< 60).map { "Paragraph \($0) of a reply that runs on, with enough words to wrap onto several lines at this width." }.joined(separator: "\n\n")
        let setting = ChatMarkdownView.tiledDrawing
        defer { ChatMarkdownView.tiledDrawing = setting }
        ChatMarkdownView.tiledDrawing = .init(threshold: 600)
        try await withRow(AiMessageView.self, landOnEnd: true, { $0.addAssistant(reply) }) { row, list, window in
            let cap = cap(in: window)
            let visibleTop = row.contentView.convert(list.listView.bounds, from: list.listView).minY
            #expect(visibleTop > 2000)
            let content = row.contextMenuPreviewContent(showingAtMost: cap)
            #expect(abs(content.rect.width - row.contentView.bounds.width) < 40)
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            let card = try card(of: preview)
            #expect(card.layout.isCut && preview.size.height <= cap)
            // Lifted from what is on screen, showing the reply's opening.
            #expect(abs(preview.target.center.y - preview.size.height / 2 - visibleTop) < 1)
            #expect(try inkedRows(card.image, in: MessageContextMenuPreview.contentPadding ..< 60) > 10)
        }
    }

    private static func makeSamplePhoto(pixels: CGSize = CGSize(width: 240, height: 160)) -> AttachmentsBar.Item {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: pixels, format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(origin: .zero, size: pixels))
        }.pngData() ?? Data()
        return .init(type: .image, name: "Generated Image", previewImage: data, imageRepresentation: data, textRepresentation: "", storageSuffix: UUID().uuidString)
    }

    @Test
    func modelReplyImageOnlyLiftsOnAPaddedCardCoveringTheImageGrid() async throws {
        try await withRow(AiMessageView.self, {
            let reply = $0.addAssistant("")
            $0.addAttachments([Self.makeSamplePhoto()], to: reply)
        }) { row, _, _ in
            let content = row.contextMenuPreviewContent(showingAtMost: 1000)
            let grid = try #require(descendants(of: row.contentView, MessageImageGrid.self).first)
            let gridRect = grid.convert(grid.bounds, to: row.contentView)
            #expect(content.padding == MessageContextMenuPreview.contentPadding && content.bubble == nil)
            #expect(isClose(content.rect, gridRect))
            #expect(content.blocks == [gridRect.minY ... gridRect.maxY])
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            #expect(preview.size == content.rect.insetBy(dx: -content.padding, dy: -content.padding).size)
            let card = try card(of: preview)
            #expect(!card.showsEllipsis)
            #expect(try inkedRows(card.image, in: content.padding ..< (content.padding + gridRect.height)) > 10)
        }
    }

    @Test
    func modelReplyWithTextAndImageLiftsOnOnePaddedCardCoveringBoth() async throws {
        try await withRow(AiMessageView.self, {
            let reply = $0.addAssistant("Here is a generated illustration.")
            $0.addAttachments([Self.makeSamplePhoto()], to: reply)
        }) { row, _, _ in
            let content = row.contextMenuPreviewContent(showingAtMost: 1000)
            let grid = try #require(descendants(of: row.contentView, MessageImageGrid.self).first)
            let gridRect = grid.convert(grid.bounds, to: row.contentView)
            let textFrame = try #require(content.textFrame)
            #expect(content.padding == MessageContextMenuPreview.contentPadding && content.bubble == nil)
            #expect(textFrame.maxY < gridRect.minY)
            #expect(isClose(content.rect, textFrame.union(gridRect)))
            #expect(content.blocks.contains(gridRect.minY ... gridRect.maxY))
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            #expect(preview.size == content.rect.insetBy(dx: -content.padding, dy: -content.padding).size)
            let card = try card(of: preview)
            #expect(!card.showsEllipsis)
            #expect(try inkedRows(card.image, in: content.padding ..< (content.padding + content.rect.height)) > 20)
        }
    }

    @Test
    func toolAttachmentsRowLiftsOnAPaddedCardCoveringTheImageGrid() async throws {
        try await withRow(ToolAttachmentsView.self, {
            let tool = $0.addTool("flowdown_script", state: 1, message: "Done")
            $0.addAttachments([Self.makeSamplePhoto()], to: tool)
        }) { row, _, _ in
            let content = row.contextMenuPreviewContent(showingAtMost: 1000)
            let grid = try #require(descendants(of: row.contentView, MessageImageGrid.self).first)
            let gridRect = grid.convert(grid.bounds, to: row.contentView)
            #expect(content.padding == MessageContextMenuPreview.contentPadding && content.bubble == nil)
            #expect(isClose(content.rect, gridRect))
            #expect(content.blocks == [gridRect.minY ... gridRect.maxY])
            let preview = try #require(row.makeContextMenuPreview())
            try expectSolid(preview)
            #expect(preview.size == content.rect.insetBy(dx: -content.padding, dy: -content.padding).size)
            let card = try card(of: preview)
            #expect(!card.showsEllipsis)
            #expect(try inkedRows(card.image, in: content.padding ..< (content.padding + gridRect.height)) > 10)
        }
    }
}

/// Stands in for UIKit's menu animator: holds what is added to it and runs it when told to.
@MainActor
private final class FakeMenuAnimator: NSObject, UIContextMenuInteractionAnimating {
    var previewViewController: UIViewController? { nil }
    private var animations: [() -> Void] = []
    private var completions: [() -> Void] = []
    func addAnimations(_ animations: @escaping () -> Void) { self.animations.append(animations) }
    func addCompletion(_ completion: @escaping () -> Void) { completions.append(completion) }
    func runAnimations() { animations.forEach { $0() } }
    func complete() { completions.forEach { $0() } }
}
