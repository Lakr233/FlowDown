@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import Litext
import MarkdownView
import Storage
import Testing
import UIKit

private func sampleReply(_ prefix: String = "Paragraph", paragraphs: Int) -> String {
    (0 ..< paragraphs).map { "\(prefix) \($0) of a reply that goes on, with `code`, **bold** text and enough words to wrap onto more lines the narrower the list gets." }.joined(separator: "\n\n")
}

@MainActor
private func makeAIEntry(in session: ConversationSession, _ text: String, attachments: MessageListView.Attachments = .init(items: [])) -> MessageListView.Entry {
    let rep = MessageListView.MessageRepresentation(from: session.addAssistant(text))
    return .aiContent(rep.id, rep, attachments)
}

@MainActor
private func makeHostedList(in window: UIWindow, entries: [MessageListView.Entry], dragged: Bool = false, landOnEnd: Bool = false) -> MessageListView {
    let list = MessageListView()
    list.frame = window.bounds
    window.addSubview(list)
    list.layoutIfNeeded()
    if dragged { list.scrollViewWillBeginDragging(list.listView) }
    list.listView.apply(entries)
    if landOnEnd { list.listView.landOnEnd() }
    list.layoutIfNeeded()
    list.listView.layoutIfNeeded()
    return list
}

@MainActor
private func waitUntilStable(atMost seconds: TimeInterval, count required: Int, sample: @MainActor () -> [CGFloat]) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    var last: [CGFloat] = [], still = 0
    while still < required, Date() < deadline {
        try await Task.sleep(for: .milliseconds(120))
        let now = sample()
        still = now == last ? still + 1 : 0
        last = now
    }
}

@Suite(.serialized)
@MainActor
struct MessageListTiledReplyTests {
    private func withList(tiling: TextLabelView.TiledDrawing?, paragraphs: Int, size: CGSize = CGSize(width: 600, height: 700), _ body: @MainActor (MessageListView, MessageListView.Entry, @MainActor (String) -> MessageListView.Entry) throws -> Void) async throws {
        let setting = ChatMarkdownView.tiledDrawing
        defer { ChatMarkdownView.tiledDrawing = setting }
        ChatMarkdownView.tiledDrawing = tiling
        try await withTemporarySession { session in
            let makeReply: @MainActor (String) -> MessageListView.Entry = { makeAIEntry(in: session, $0) }
            let entries = [makeReply("A short reply before it."), makeReply(sampleReply(paragraphs: paragraphs)), makeReply("A short reply after it.")]
            try withWindow(size: size) { window, _ in
                try body(makeHostedList(in: window, entries: entries, dragged: true), entries[1], makeReply)
            }
        }
    }

    private func label(of entry: MessageListView.Entry, in list: MessageListView) throws -> TextLabelView {
        try #require(list.listView.rowView(for: entry.id) as? AiMessageView).markdownView.textLabelView
    }

    private func tiles(of label: TextLabelView) -> [CGRect] {
        (label.layer.sublayers ?? []).filter { String(describing: type(of: $0)) == "TextLabelTileLayer" }.map(\.frame).sorted { $0.minY < $1.minY }
    }

    private func uncovered(_ label: TextLabelView, in list: MessageListView) -> CGFloat {
        let shown = label.convert(list.listView.bounds, from: list.listView).intersection(label.bounds)
        guard !shown.isNull, shown.height > 0 else { return 0 }
        var covered = shown.minY
        for frame in tiles(of: label) where frame.minY <= covered + 0.01 { covered = max(covered, frame.maxY) }
        return max(0, shown.maxY - covered)
    }

    private func scroll(_ list: MessageListView, to y: CGFloat) {
        let lv = list.listView
        lv.contentOffset = CGPoint(x: 0, y: min(max(lv.minimumContentOffset.y, y.rounded()), lv.maximumContentOffset.y))
        lv.layoutIfNeeded()
    }

    @Test
    func `tiled replies cover viewport across jumps, layout passes, width changes, rows above, and threshold`() async throws {
        try await withList(tiling: ChatMarkdownView.tiledDrawing, paragraphs: 140) { list, entry, makeReply in
            let lv = list.listView
            let rect = lv.rectForRow(at: 1)
            #expect(rect.height > 4096)
            for offset in [rect.minY - 200, rect.minY + 900, rect.midY, rect.maxY - 300, rect.minY + 2600, rect.minY + 40, rect.maxY - 700] {
                scroll(list, to: offset)
                let lbl = try label(of: entry, in: list)
                let tileFrames = tiles(of: lbl)
                #expect(lbl.bounds.height > 4096 && !tileFrames.isEmpty && tileFrames.count < Int(lbl.bounds.height / 512) && uncovered(lbl, in: list) == 0, "at \(offset)")
            }

            scroll(list, to: lv.rectForRow(at: 1).midY)
            let midLabel = try label(of: entry, in: list)
            midLabel.layoutIfNeeded()
            #expect(!midLabel.layer.needsLayout() && uncovered(midLabel, in: list) == 0)
            lv.layoutContent()
            #expect(midLabel.layer.needsLayout())

            for width: CGFloat in [380, 600, 450, 320, 600] {
                list.frame.size.width = width
                list.layoutIfNeeded()
                lv.layoutIfNeeded()
                let lbl = try label(of: entry, in: list)
                #expect(lbl.bounds.height > 4096 && !tiles(of: lbl).isEmpty && uncovered(lbl, in: list) == 0, "at width \(width)")
            }

            scroll(list, to: lv.rectForRow(at: 1).midY)
            let before = lv.rectForRow(at: 1).minY
            let after = lv.content[2]
            for paragraphs in [80, 1, 200] {
                lv.apply([makeReply(sampleReply(paragraphs: paragraphs)), entry, after])
                lv.layoutIfNeeded()
                let lbl = try label(of: entry, in: list)
                #expect(!tiles(of: lbl).isEmpty && uncovered(lbl, in: list) == 0, "with \(paragraphs) paragraphs above")
            }
            #expect(lv.rectForRow(at: 1).minY != before)
        }

        try await withList(tiling: ChatMarkdownView.tiledDrawing, paragraphs: 12) { list, entry, _ in
            scroll(list, to: list.listView.rectForRow(at: 1).minY)
            let lbl = try label(of: entry, in: list)
            #expect(lbl.bounds.height < 4096 && tiles(of: lbl).isEmpty)
        }
    }

    private struct Picture: Equatable {
        var width = 0, height = 0, pixels = Data()

        func describeDifference(from other: Picture) -> String {
            guard pixels.count == other.pixels.count, height > 0 else { return "sizes differ" }
            let strideBytes = width * 4
            var bytes = 0, worst = 0, firstRow = -1, lastRow = -1
            for index in 0 ..< pixels.count where pixels[index] != other.pixels[index] {
                bytes += 1
                worst = max(worst, abs(Int(pixels[index]) - Int(other.pixels[index])))
                let row = index / strideBytes
                if firstRow < 0 { firstRow = row }
                lastRow = row
            }
            return "\(bytes) bytes differ by up to \(worst), in rows \(firstRow)...\(lastRow) of \(height)"
        }

        func inkedRows(in rows: Range<Int>) -> Int {
            guard width > 0, pixels.count >= 4 else { return 0 }
            let strideBytes = width * 4, ground = Array(pixels.prefix(4))
            return rows.count { row in
                stride(from: row * strideBytes, to: (row + 1) * strideBytes, by: 4).contains { !pixels[$0 ..< $0 + 4].elementsEqual(ground) }
            }
        }
    }

    private static func picture(_ image: UIImage) throws -> Picture {
        let cg = try #require(image.cgImage)
        var pixels = Data(count: cg.width * cg.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        try #require(drawn)
        return Picture(width: cg.width, height: cg.height, pixels: pixels)
    }

    @Test
    func `Copy as Image and Save Image render the full tiled reply pixel-identically to a whole bitmap`() async throws {
        @MainActor
        func copied(tiling: TextLabelView.TiledDrawing?) async throws -> Picture {
            var result = Picture()
            try await withList(tiling: tiling, paragraphs: 40, size: CGSize(width: 360, height: 500)) { list, entry, _ in
                scroll(list, to: list.listView.rectForRow(at: 1).midY)
                let lbl = try label(of: entry, in: list)
                #expect(lbl.bounds.height > 2000 && tiles(of: lbl).isEmpty == (tiling == nil))
                result = try Self.picture(MessageListView.image(ofRow: #require(list.listView.rowView(for: entry.id))))
            }
            return result
        }
        let copyTiled = try await copied(tiling: .init(threshold: 600))
        let copyWhole = try await copied(tiling: nil)
        let band = copyTiled.height / 8
        #expect(copyTiled.width == copyWhole.width && copyTiled.height == copyWhole.height && copyTiled == copyWhole, "\(copyTiled.describeDifference(from: copyWhole))")
        #expect(copyTiled.inkedRows(in: 0 ..< band) > 10 && copyTiled.inkedRows(in: copyTiled.height / 2 ..< copyTiled.height / 2 + band) > 10 && copyTiled.inkedRows(in: copyTiled.height - band ..< copyTiled.height) > 10)

        let setting = ChatMarkdownView.tiledDrawing
        defer { ChatMarkdownView.tiledDrawing = setting }
        try await withTemporarySession { session in
            session.addUser("Write it all out.")
            session.addAssistant(sampleReply(paragraphs: 30))
            session.notifyMessagesDidChange()
            try await withAsyncWindow(size: CGSize(width: 400, height: 700)) { window, controller in
                window.layoutIfNeeded()
                @MainActor
                func saved(tiling: TextLabelView.TiledDrawing?) async throws -> Picture {
                    ChatMarkdownView.tiledDrawing = tiling
                    let view = ConversationCaptureView(session: session, preset: .small)
                    let image = await withCheckedContinuation { c in view.capture(controller: controller) { c.resume(returning: $0) } }
                    var tall = 0, queue: [UIView] = [view]
                    while let next = queue.popLast() {
                        queue.append(contentsOf: next.subviews)
                        if let lbl = next as? TextLabelView, lbl.bounds.height > 600 {
                            tall += 1
                            #expect(tiles(of: lbl).isEmpty && lbl.tiledDrawing == tiling)
                        }
                    }
                    #expect(tall == 1)
                    return try Self.picture(#require(image))
                }
                let saveTiled = try await saved(tiling: .init(threshold: 600))
                let saveWhole = try await saved(tiling: nil)
                let saveBand = saveTiled.height / 8
                #expect(saveTiled.height > 1500 && saveTiled == saveWhole, "\(saveTiled.describeDifference(from: saveWhole))")
                #expect(saveTiled.inkedRows(in: saveTiled.height / 2 ..< saveTiled.height / 2 + saveBand) > 10 && saveTiled.inkedRows(in: saveTiled.height - 3 * saveBand ..< saveTiled.height - 2 * saveBand) > 10)
            }
        }
    }
}

@Suite(.serialized)
@MainActor
struct MessageListOwnRowHeightTests {
    private func withList(_ body: @MainActor (MessageListView, MessageListView.MessageRepresentation, MessageListView.Entry) throws -> Void) async throws {
        try await withTemporarySession { session in
            let message = MessageListView.MessageRepresentation(from: session.addAssistant(sampleRichMarkdown))
            let list = MessageListView()
            list.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            list.layoutIfNeeded()
            try body(list, message, .aiContent(message.id, message, .init(items: [])))
        }
    }

    private func pooledHeight(_ list: MessageListView, _ message: MessageListView.MessageRepresentation, width: CGFloat) -> CGFloat {
        list.aiRowHeight(for: message, of: .aiContent("unlisted", message, .init(items: [])), inListWidth: width, buildsRow: false)
    }

    @Test
    func `own row measurement builds once, matches pooled heights across widths, prepares in two slices, and skips streaming or stale updates`() async throws {
        try await withList { list, message, entry in
            _ = list.aiRowHeight(for: message, of: entry, inListWidth: 600, buildsRow: false)
            #expect(list.listView.row(for: entry.id) == nil)
            let height = list.aiRowHeight(for: message, of: entry, inListWidth: 600, buildsRow: true)
            let built = try #require(list.listView.row(for: entry.id) as? AiMessageView)
            #expect(built.superview == nil && abs(height - pooledHeight(list, message, width: 600)) < 0.5)

            list.listView.apply([entry])
            list.listView.layoutIfNeeded()
            #expect(list.listView.rowView(for: entry.id) === built && abs(built.bounds.height - height) < 0.5)

            for width in stride(from: CGFloat(320), through: 900, by: 58) {
                let own = list.aiRowHeight(for: message, of: entry, inListWidth: width, buildsRow: false)
                #expect(abs(own - pooledHeight(list, message, width: width)) < 0.5, "width \(width)")
            }

            var longer = message
            longer.content = sampleRichMarkdown + "\n\nAnd a paragraph the row has not been handed yet."
            let updatedHeight = list.aiRowHeight(for: longer, of: .aiContent(longer.id, longer, .init(items: [])), inListWidth: 600, buildsRow: true)
            #expect(abs(updatedHeight - pooledHeight(list, longer, width: 600)) < 0.5 && updatedHeight > built.bounds.height)

            let package = list.markdownPackageCache.package(for: longer, theme: list.theme)
            built.setMarkdownPackage(package, for: longer.id, isStreaming: false)
            #expect(built.contentHeight(showing: package, width: 500) == nil)
        }
        try await withList { list, message, entry in
            list.listView.apply([entry])
            list.listView.layoutIfNeeded()
            let row = try #require(list.listView.rowView(for: entry.id) as? AiMessageView)
            #expect(abs(row.bounds.height - pooledHeight(list, message, width: 600)) < 0.5)
        }
        try await withList { list, message, entry in
            #expect(list.prepareAiRow(for: message, of: entry, inListWidth: 600))
            let built = try #require(list.listView.row(for: entry.id) as? AiMessageView)
            #expect(built.typesetWidth == nil && !list.prepareAiRow(for: message, of: entry, inListWidth: 600))
            #expect(list.listView.row(for: entry.id) === built && built.typesetWidth != nil && !list.prepareAiRow(for: message, of: entry, inListWidth: 600))
            list.listView.apply([entry])
            list.listView.layoutIfNeeded()
            #expect(list.listView.rowView(for: entry.id) === built && abs(built.bounds.height - pooledHeight(list, message, width: 600)) < 0.5)
        }
        try await withList { list, message, _ in
            var streaming = message
            streaming.isStreaming = true
            let entry = MessageListView.Entry.aiContent(streaming.id, streaming, .init(items: []))
            #expect(!list.prepareAiRow(for: streaming, of: entry, inListWidth: 600) && list.listView.row(for: entry.id) == nil)
            #expect(list.aiRowHeight(for: streaming, of: entry, inListWidth: 600, buildsRow: true) > 0 && list.listView.row(for: entry.id) == nil)
        }
    }
}

@Suite(.serialized)
@MainActor
struct MessageListFollowEndAndPreparationTests {
    private func distanceFromEnd(_ list: MessageListView) -> CGFloat { abs(list.listView.maximumContentOffset.y - list.listView.contentOffset.y) }
    private func rest(_ list: MessageListView) async throws { try await waitUntilStable(atMost: 8, count: 4) { [list.listView.contentOffset.y, list.listView.contentSize.height] } }

    private func withListAtItsEnd(size: CGSize = CGSize(width: 700, height: 600), _ body: @MainActor (MessageListView) async throws -> Void) async throws {
        try await withTemporarySession { session in
            let entries = (0 ..< 12).map { makeAIEntry(in: session, sampleReply("Reply \($0)", paragraphs: 6 + $0 % 5)) }
            try await withAsyncWindow(size: size) { window, _ in
                let list = makeHostedList(in: window, entries: entries, landOnEnd: true)
                try await rest(list)
                #expect(distanceFromEnd(list) <= 2)
                try await body(list)
            }
        }
    }

    @Test
    func `list follows end across resizes unless reader scrolled away`() async throws {
        try await withListAtItsEnd { list in
            let height = list.listView.contentSize.height
            list.frame.size.width = 380
            list.layoutIfNeeded()
            try await rest(list)
            #expect(list.listView.contentSize.height > height + 200 && distanceFromEnd(list) <= 2)
            list.frame.size.height = 320
            list.layoutIfNeeded()
            try await rest(list)
            #expect(distanceFromEnd(list) <= 2)
        }
        try await withListAtItsEnd(size: CGSize(width: 420, height: 600)) { list in
            for width: CGFloat in [760, 400, 620, 360] {
                list.frame.size.width = width
                list.layoutIfNeeded()
                try await rest(list)
                #expect(distanceFromEnd(list) <= 2, "at width \(width)")
            }
        }
        try await withListAtItsEnd { list in
            let lv = list.listView
            list.scrollViewWillBeginDragging(lv)
            lv.contentOffset = CGPoint(x: 0, y: (lv.maximumContentOffset.y / 2).rounded())
            lv.layoutIfNeeded()
            list.frame.size.width = 380
            list.layoutIfNeeded()
            try await rest(list)
            #expect(distanceFromEnd(list) > 400)
        }
    }

    @Test
    func `preparation range mounts off-screen replies while the list stands still`() async throws {
        #expect(MessageListView().listView.preparationRange == .viewports(ahead: 3, behind: 1))
        try await withTemporarySession { session in
            let entries = (0 ..< 16).map { makeAIEntry(in: session, sampleReply("Reply \($0)", paragraphs: 6 + $0 % 3)) }
            try await withAsyncWindow(size: CGSize(width: 400, height: 500)) { window, _ in
                let list = makeHostedList(in: window, entries: entries, landOnEnd: true)
                let lv = list.listView
                try await waitUntilStable(atMost: 15, count: 5) {
                    lv.setNeedsLayout()
                    lv.layoutIfNeeded()
                    return [lv.contentSize.height, CGFloat(lv.visibleRowViews.count)]
                }
                let screen = lv.bounds.height
                #expect(lv.contentSize.height > screen * 6 && distanceFromEnd(list) <= 2)
                #expect(lv.bounds.minY - (lv.visibleRowViews.map(\.frame.minY).min() ?? lv.bounds.minY) >= screen * 2)
            }
        }
    }
}

@Suite(.serialized)
@MainActor
struct MessageListErrorAndRetainingTests {
    private final class Row: ListRowView {}

    @Test
    func `error document parsing, popover presentation, and failed turn entries behave as expected`() async throws {
        let document = ReplyErrorDocument.document(for: "The request timed out.")
        #expect(ReplyErrorDocument.description(in: document) == "The request timed out." && ReplyErrorDocument.description(in: document, isStreaming: true) == "The request timed out.")
        let legacy = "```\nInvalid API key."
        #expect(ReplyErrorDocument.description(in: legacy) == "Invalid API key." && ReplyErrorDocument.description(in: legacy, isStreaming: true) == nil)
        for nonError in ["Here is the plan.", "```\nlet x = 1\n```", "```swift\nlet x = 1", "```error\n"] { #expect(ReplyErrorDocument.description(in: nonError) == nil) }

        #expect(ErrorMessageView.line(of: "Bad request\n\n  details:\tnone ") == "Bad request details: none")
        let controller = ErrorDetailController(details: "Invalid API key.", sourceView: UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 20)))
        let presentation = try #require(controller.popoverPresentationController)
        #expect(controller.modalPresentationStyle == .popover && controller.preferredContentSize.width == ErrorDetailController.width)
        #expect(controller.adaptivePresentationStyle(for: presentation, traitCollection: UITraitCollection(horizontalSizeClass: .compact)) == .none)
        #expect(ErrorDetailController.contentSize(for: String(repeating: "A long error line. ", count: 400), width: ErrorDetailController.width).height <= ErrorDetailController.maximumTextHeight + 100)

        try await withTemporarySession { session in
            session.addUser("Hello")
            session.addAssistant(ReplyErrorDocument.document(for: "Unauthorized (401)"))
            for isExecuting in [false, true] {
                let entries = session.nonHintEntries(isExecuting: isExecuting)
                #expect(entries.count == 2 && entries[1].errorDescription == "Unauthorized (401)")
            }
        }
        try await withTemporarySession { session in
            session.addUser("Write code")
            session.addAssistant("```\nlet x = 1")
            let entries = session.nonHintEntries(isExecuting: true)
            #expect(entries.count == 2 && entries[1].aiReply != nil)
        }
    }

    /// iPhone, iPad and Mac widths, body text from the smallest to the largest accessibility size, in light and dark.
    @Test(arguments: [320, 390, 744, 1400] as [CGFloat], [14, 17, 28, 53] as [CGFloat])
    func `an error stays on one line, cut at its end before the arrow when it is too long`(width: CGFloat, fontSize: CGFloat) async throws {
        try await withTemporarySession { session in
            let notice = "此回复尚未保存：未能保存该文件，因为空间不足。"
            let texts = ["Failed", notice, "This reply hasn't been saved yet: the volume is out of space.", String(repeating: "No answer from the server. ", count: 40)]
            let entries = texts.map { text -> MessageListView.Entry in
                let rep = MessageListView.MessageRepresentation(from: session.addAssistant(ReplyErrorDocument.document(for: text)))
                return .error(rep.id, rep, text)
            }
            for style in [UIUserInterfaceStyle.light, .dark] {
                try withWindow(size: CGSize(width: width, height: 1200)) { window, _ in
                    window.overrideUserInterfaceStyle = style
                    let list = makeHostedList(in: window, entries: [])
                    list.theme.fonts.body = .systemFont(ofSize: fontSize)
                    list.listView.apply(entries)
                    list.listView.layoutIfNeeded()
                    let insets = MessageListView.listRowInsets(for: width)
                    let oneLine = ActivitySummaryView.headerHeight(font: ErrorMessageView.font(from: list.theme.fonts.body))
                    var isCut: [Bool] = []
                    for (index, entry) in entries.enumerated() {
                        let row = try #require(list.listView.rowView(for: entry.id) as? ErrorMessageView)
                        row.layoutIfNeeded()
                        let button = try #require(row.contentView.subviews.first), room = row.contentView.bounds.width
                        let label = try #require(button.subviews.compactMap { $0 as? UILabel }.first), chevron = try #require(button.subviews.compactMap { $0 as? UIImageView }.first)
                        #expect(row.bounds.height == oneLine + insets.bottom && button.frame.height == oneLine, "\(texts[index]) takes \(row.bounds.height)")
                        #expect(label.numberOfLines == 1 && label.lineBreakMode == .byTruncatingTail && label.textColor == .systemRed)
                        #expect(label.frame.height == oneLine && chevron.frame.minX >= label.frame.maxX && chevron.frame.midY == label.frame.midY)
                        #expect(button.frame.maxX <= room + 0.5, "\(texts[index]) goes past its row")
                        isCut.append(label.intrinsicContentSize.width > label.bounds.width + 1)
                        if isCut[index] { #expect(button.frame.width >= room - 1, "\(texts[index]) is cut although there is room") }
                    }
                    #expect(isCut.first == false && isCut.last == true, "\(isCut)")
                    if fontSize == 17 { #expect(isCut[1] == (width < 500), "the notice: \(isCut)") }
                }
            }
        }
    }

    @Test
    func retainedRows_preserveIdentityNeverReuseDropOnRemovalAndResizeOffScreen() throws {
        @MainActor
        func makeList() -> (MessageListView.RetainingListView, [MessageListView.Entry]) {
            let list = MessageListView.RetainingListView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
            list.rows { ListRow(Row.self).height { _, _ in 100 } }
            let entries = (0 ..< 20).map { MessageListView.Entry.hint("\($0)", "\($0)") }
            list.apply(entries)
            list.layoutIfNeeded()
            return (list, entries)
        }
        @MainActor
        func scroll(_ list: MessageListView.RetainingListView, toY y: CGFloat) {
            list.contentOffset = CGPoint(x: 0, y: y)
            list.setNeedsLayout()
            list.layoutIfNeeded()
        }

        let (list, entries) = makeList()
        let topRows = list.visibleRowViews.map(ObjectIdentifier.init)
        let row = try #require(list.rowView(for: entries[0].id))
        scroll(list, toY: list.maximumContentOffset.y)
        #expect(list.rowView(for: entries[0].id) == nil && row.superview == nil && !list.visibleRowViews.contains { $0 === row })
        #expect(!entries.isEmpty && Set(topRows).isDisjoint(with: list.visibleRowViews.map(ObjectIdentifier.init)))
        scroll(list, toY: 0)
        #expect(list.rowView(for: entries[0].id) === row)

        let (list2, entries2) = makeList()
        weak let dropped = list2.rowView(for: entries2[0].id)
        #expect(dropped != nil)
        scroll(list2, toY: list2.maximumContentOffset.y)
        list2.apply(Array(entries2.dropFirst()))
        list2.apply(entries2)
        scroll(list2, toY: 0)
        #expect(list2.rowView(for: entries2[0].id) !== dropped)

        let (list3, entries3) = makeList()
        list3.preparedRowHeight = { entry, _ in entry.id == entries3[1].id ? nil : 100 }
        let prepared = try #require(list3.rowView(for: entries3[0].id))
        let declined = try #require(list3.rowView(for: entries3[1].id))
        scroll(list3, toY: list3.maximumContentOffset.y)
        list3.frame.size.width = 280
        list3.layoutIfNeeded()
        #expect(prepared.bounds.width == 320 && !list3.prepareRetainedRows(budget: .infinity) && prepared.bounds.size == CGSize(width: 280, height: 100) && declined.bounds.width == 320)
    }
}

@Suite(.serialized)
@MainActor
struct MessageListAssistantAndToolAttachmentsTests {
    private static func makeImageItem(width: CGFloat = 240, height: CGFloat = 160, name: String = "Generated Image") -> AttachmentsBar.Item {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(origin: .zero, size: CGSize(width: width, height: height)))
        }.pngData() ?? Data()
        return .init(type: .image, name: name, previewImage: data, imageRepresentation: data, textRepresentation: "", storageSuffix: UUID().uuidString)
    }

    private static func descendants<View: UIView>(of view: UIView, _: View.Type) -> [View] {
        view.subviews.flatMap { subview in [subview as? View].compactMap { $0 } + descendants(of: subview, View.self) }
    }

    private static func menuTitles(_ menu: UIMenu) -> Set<String> {
        var titles: Set<String> = []
        for child in menu.children {
            if !child.title.isEmpty { titles.insert(child.title) }
            if let sub = child as? UIMenu { titles.formUnion(menuTitles(sub)) }
        }
        return titles
    }

    @Test
    func `image-only assistant row hides markdown, aligns left in LTR, mirrors in RTL, and omits text-only menu actions`() async throws {
        try await withTemporarySession { session in
            session.addUser("Draw a square.")
            let assistant = session.addAssistant("")
            let item = Self.makeImageItem(width: 200, height: 150)
            session.addAttachments([item], to: assistant)

            let entries = session.nonHintEntries()
            #expect(entries.count == 2)
            #expect(entries[1].aiReply?.content == "" && entries[1].aiAttachments?.items.count == 1)

            try withWindow(size: CGSize(width: 600, height: 800)) { window, _ in
                let list = makeHostedList(in: window, entries: entries)
                list.session = session
                let row = try #require(list.listView.rowView(for: entries[1].id) as? AiMessageView)
                row.layoutIfNeeded()

                #expect(row.markdownView.isHidden && row.markdownView.frame == .zero)
                #expect(!row.attachmentsView.isHidden && row.attachmentsView.frame.minY == 0)
                let grid = try #require(Self.descendants(of: row.attachmentsView, MessageImageGrid.self).first)
                #expect(abs(grid.frame.minX) < 0.5, "leading-aligned in LTR: \(grid.frame)")
                #expect(grid.frame.width > 0 && grid.frame.width < row.contentView.bounds.width)

                // Height equals pure attachment height + bottom inset (zero blank text height).
                let expectedContentHeight = ceil(MessageAttachmentsView.height(
                    for: [item], width: row.contentView.bounds.width,
                    maximumPreviewHeight: row.attachmentHeightLimit, displayScale: row.displayScale,
                ))
                #expect(abs(row.contentView.bounds.height - expectedContentHeight) < 1.0)

                // RTL mirrors grid to trailing edge.
                row.attachmentsView.semanticContentAttribute = .forceRightToLeft
                row.attachmentsView.setNeedsLayout()
                row.attachmentsView.layoutIfNeeded()
                #expect(abs(grid.frame.maxX - row.attachmentsView.bounds.width) < 0.5, "mirrored in RTL: \(grid.frame)")

                // Context menu omits text-only actions on image-only assistant replies, keeps Retry/Copy as Image/Delete,
                // and omits Delete w/ After when it is the last message.
                let menu = try #require(list.contextMenu(for: entries[1], referenceView: row))
                let titles = Self.menuTitles(menu)
                #expect(!titles.contains(String(localized: "Copy")))
                #expect(!titles.contains(String(localized: "View Raw")))
                #expect(!titles.contains(String(localized: "Rewrite")))
                #expect(!titles.contains(String(localized: "Edit")))
                #expect(!titles.contains(String(localized: "Share")))
                #expect(titles.contains(String(localized: "Retry")))
                #expect(titles.contains(String(localized: "Copy as Image")))
                #expect(titles.contains(String(localized: "Delete")))
                #expect(!titles.contains(String(localized: "Delete w/ After")))

                // Once another message follows, Delete w/ After appears.
                session.addUser("Draw another one.")
                let updatedEntries = session.nonHintEntries()
                list.listView.apply(updatedEntries)
                list.listView.layoutIfNeeded()
                let updatedMenu = try #require(list.contextMenu(for: updatedEntries[1], referenceView: row))
                let updatedTitles = Self.menuTitles(updatedMenu)
                #expect(updatedTitles.contains(String(localized: "Delete w/ After")))
            }
        }
    }

    @Test
    func `text-plus-image assistant row stacks markdown, spacing, attachments, and previous versions footer`() async throws {
        try await withTemporarySession { session in
            session.addUser("Draw a cat.")
            let assistant = session.addAssistant("Here is your cat.")
            let item = Self.makeImageItem(width: 240, height: 180)
            session.addAttachments([item], to: assistant)
            session.encodePreviousVersions([AssistantReplyVersion(document: "Older attempt")], on: assistant)

            let entries = session.nonHintEntries()
            #expect(entries.count == 2)
            #expect(entries[1].aiReply?.content == "Here is your cat." && entries[1].aiAttachments?.items.count == 1)

            try withWindow(size: CGSize(width: 600, height: 800)) { window, _ in
                let list = makeHostedList(in: window, entries: entries)
                list.session = session
                let row = try #require(list.listView.rowView(for: entries[1].id) as? AiMessageView)
                row.layoutIfNeeded()

                #expect(!row.markdownView.isHidden && row.markdownView.frame.height > 0)
                #expect(!row.attachmentsView.isHidden && row.attachmentsView.frame.height > 0)
                #expect(abs(row.attachmentsView.frame.minY - (row.markdownView.frame.maxY + MessageListView.rowSpacing)) < 1.0)
                let buttons = row.contentView.subviews.compactMap { $0 as? UIButton }.filter { !$0.isHidden }
                let versionsButton = try #require(buttons.first)
                #expect(versionsButton.frame.minY >= row.attachmentsView.frame.maxY + AiMessageView.previousVersionsTopSpacing - 0.5)

                // Text+image assistant keeps Copy/View Raw/Rewrite/Edit/Share in its menu.
                let menu = try #require(list.contextMenu(for: entries[1], referenceView: row))
                let titles = Self.menuTitles(menu)
                #expect(titles.contains(String(localized: "Copy")))
                #expect(titles.contains(String(localized: "Edit")))
                #expect(titles.contains(String(localized: "Retry")))
            }
        }
    }

    @Test
    func `tool attachments render in a left-aligned ToolAttachmentsView right below ActivitySummary`() async throws {
        try await withTemporarySession { session in
            session.addUser("Read logo.png")
            let tool = session.addTool("flowdown_script", state: 1, message: "Collected 1 attachments from tool flowdown_script.")
            let item = Self.makeImageItem(width: 180, height: 180, name: "Tool Provided Image")
            session.addAttachments([item], to: tool)
            session.addAssistant("Here is the logo.")

            let entries = session.nonHintEntries()
            #expect(entries.count == 4, "user, activity, toolAttachments, aiContent: \(entries.map(\.id))")
            #expect(entries[1].activity != nil)
            #expect(entries[2].toolAttachments?.items.count == 1)
            #expect(entries[3].aiReply?.content == "Here is the logo.")

            try withWindow(size: CGSize(width: 600, height: 800)) { window, _ in
                let list = makeHostedList(in: window, entries: entries)
                list.session = session
                let row = try #require(list.listView.rowView(for: entries[2].id) as? ToolAttachmentsView)
                row.layoutIfNeeded()
                let grid = try #require(Self.descendants(of: row.attachmentsView, MessageImageGrid.self).first)
                #expect(abs(grid.frame.minX) < 0.5 && grid.frame.width > 0)
                let expectedHeight = ToolAttachmentsView.height(
                    for: .init(items: [item]), containerWidth: row.contentView.bounds.width,
                    attachmentHeightLimit: row.attachmentHeightLimit, displayScale: row.displayScale,
                )
                #expect(abs(row.contentView.bounds.height - expectedHeight) < 1.0)

                let menu = try #require(list.contextMenu(for: entries[2], referenceView: row))
                #expect(Self.menuTitles(menu) == [String(localized: "Copy as Image"), String(localized: "Share")])
            }
        }
    }

    /// The list left its rows their touches while it scrolled: lifting the finger opened the picture, the file or the error it was on.
    @Test
    func `a scroll of the list takes the finger from whatever is under it, a button too`() async throws {
        try await withTemporarySession { session in
            let picture = Self.makeImageItem(width: 120, height: 80)
            session.addAttachments([picture], to: session.addUser("What is this?"))
            try withWindow(size: CGSize(width: 600, height: 800)) { window, _ in
                let list = makeHostedList(in: window, entries: session.nonHintEntries()).listView
                let button = try #require(Self.descendants(of: list, MessageImageGrid.self).first?.tiles.first)
                #expect(list.panGestureRecognizer.cancelsTouchesInView && list.canCancelContentTouches && list.touchesShouldCancel(in: button))
            }
        }
    }

    /// The heights went by the turned screen while the rows on it kept the old one: a picture covered the rows below it.
    @Test
    func `a picture stays as high as the room its row keeps for it when the screen turns, either way, on the screen or scrolled away`() async throws {
        try await withTemporarySession { session in
            let picture = Self.makeImageItem(width: 1200, height: 900)
            session.addAttachments([picture], to: session.addUser("What is this?"))
            session.addAttachments([picture], to: session.addTool("flowdown_script", state: 1, message: "Done"))
            session.addAttachments([picture], to: session.addAssistant("A square."))
            try withWindow(size: CGSize(width: 600, height: 500)) { window, _ in
                let entries = session.nonHintEntries()
                let list = makeHostedList(in: window, entries: entries)
                var besidesThePicture: [String: CGFloat] = [:]
                for limit in [285, 201, 285] as [CGFloat] {
                    list.setAttachmentLimits(height: limit, displayScale: 3)
                    for showsEnd in [false, true] {
                        list.listView.layoutIfNeeded()
                        list.listView.contentOffset.y = showsEnd ? list.listView.maximumContentOffset.y : 0
                        list.listView.layoutIfNeeded()
                        for entry in entries {
                            guard let row = list.listView.rowView(for: entry.id) as? AttachmentRowView else { continue }
                            row.layoutIfNeeded()
                            let grid = try #require(Self.descendants(of: row, MessageImageGrid.self).first)
                            #expect(abs(grid.bounds.height - limit) <= 3, "\(entry.id): \(grid.bounds.height) of \(limit)")
                            let rest = row.contentView.bounds.height - grid.bounds.height
                            #expect(abs(rest - besidesThePicture[entry.id, default: rest]) <= 1, "\(entry.id): \(rest) at \(limit)")
                            besidesThePicture[entry.id] = rest
                        }
                    }
                }
                #expect(besidesThePicture.count == 3, "sent, from a tool, in the reply")
            }
        }
    }

    @Test
    func `PreviousVersionsController renders image-only previous version card without markdown or Copy button`() throws {
        let item = Self.makeImageItem(width: 220, height: 140)
        let imageVersion = AssistantReplyVersion(id: "ver-img", document: "", reasoningContent: "")
        let controller = PreviousVersionsController(
            versions: [imageVersion],
            theme: ChatMarkdownView.chatTheme(from: .default),
            attachmentsForVersion: { $0 == "ver-img" ? [item] : [] },
            onRestore: { _ in },
        )
        try withWindow(size: CGSize(width: 500, height: 700)) { window, host in
            controller.view.frame = host.view.bounds
            host.view.addSubview(controller.view)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            let markdowns = Self.descendants(of: controller.view, ChatMarkdownView.self)
            #expect(markdowns.count == 1 && markdowns[0].isHidden && markdowns[0].frame == .zero)
            let grids = Self.descendants(of: controller.view, MessageImageGrid.self)
            #expect(grids.count == 1 && grids[0].frame.height > 0 && grids[0].frame.width > 0)
            let copyTitle = String(localized: "Copy")
            let copyButtons = Self.descendants(of: controller.view, UIButton.self).filter { $0.configuration?.title == copyTitle }
            #expect(copyButtons.count == 1 && copyButtons[0].isHidden)
        }
    }
}
