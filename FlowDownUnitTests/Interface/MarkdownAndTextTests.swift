@preconcurrency @testable import FlowDown
import Foundation
import Litext
import MarkdownParser
import MarkdownView
import Storage
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct MarkdownSizingAndCacheTests {
    @Test
    func `pooled sizing matches fresh views, reuses on width change, and rebuilds on content or theme change`() async throws {
        try await withTemporarySession { session in
            var message = MessageListView.MessageRepresentation(from: session.addAssistant(sampleRichMarkdown))
            let theme = MarkdownTheme.default
            let pool = MessageListView.MarkdownSizingViewPool()
            for width in stride(from: CGFloat(220), through: 520, by: 20) {
                let pooled = pool.view(for: message, theme: theme) { makeMarkdownContent(sampleRichMarkdown, theme: theme) }.boundingSize(for: width).height
                let ref = MarkdownTextView()
                ref.theme = theme
                ref.setContentImmediately(makeMarkdownContent(sampleRichMarkdown, theme: theme))
                let refHeight = ref.boundingSize(for: width).height
                ref.reset()
                #expect(abs(pooled - refHeight) < 0.5, "width \(width): \(pooled) vs \(refHeight)")
            }

            let pool2 = MessageListView.MarkdownSizingViewPool()
            var builds = 0
            let build: @MainActor (String, MarkdownTheme) -> MarkdownContent = { text, t in
                builds += 1
                return makeMarkdownContent(text, theme: t)
            }
            let first = pool2.view(for: message, theme: theme) { build(sampleRichMarkdown, theme) }
            _ = first.boundingSize(for: 300)
            let second = pool2.view(for: message, theme: theme) { build(sampleRichMarkdown, theme) }
            _ = second.boundingSize(for: 420)
            #expect(first === second && builds == 1)

            message.content = sampleRichMarkdown + "\n\nOne more paragraph."
            _ = pool2.view(for: message, theme: theme) { build(message.content, theme) }
            #expect(builds == 2)

            var otherTheme = theme
            otherTheme.fonts.body = .systemFont(ofSize: theme.fonts.body.pointSize + 3)
            _ = pool2.view(for: message, theme: otherTheme) { build(message.content, otherTheme) }
            #expect(builds == 3)
        }
    }

    @Test
    func `package cache reuses unchanged content and rebuilds on theme or streaming change`() {
        func rep(_ text: String) -> MessageListView.MessageRepresentation {
            let m = Message(deviceId: "MarkdownPackageCacheTests")
            m.update(\.role, to: .assistant)
            m.update(\.document, to: text)
            return .init(from: m)
        }
        let message = rep("Inline math $x^2$ next to body text.")
        let cache = MessageListView.MarkdownPackageCache(), theme = MarkdownTheme.default
        let original = cache.package(for: message, theme: theme)
        #expect(original === cache.package(for: message, theme: theme))

        var scaledTheme = theme
        scaledTheme.fonts.body = .systemFont(ofSize: theme.fonts.body.pointSize + 4)
        let scaled = cache.package(for: message, theme: scaledTheme)
        #expect(scaled !== original && cache.package(for: message, theme: scaledTheme) === scaled && cache.package(for: message, theme: theme) !== scaled)

        var streaming = rep("Some **bo")
        streaming.isStreaming = true
        let streamed = cache.package(for: streaming, theme: theme)
        streaming.isStreaming = false
        let finished = cache.package(for: streaming, theme: theme)
        #expect(streamed !== finished && cache.package(for: streaming, theme: theme) === finished)
    }

    @Test
    func `inline code color identity, tiled drawing defaults, tile invalidation, and render cache options`() throws {
        func inlineCodeColor(in view: ChatMarkdownView) throws -> UIColor {
            let text = view.textLabelView.attributedText
            var color: UIColor?
            text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { font, range, stop in
                guard let font = font as? UIFont, font == view.theme.fonts.codeInline else { return }
                color = text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
                stop.pointee = true
            }
            return try #require(color)
        }

        let view = ChatMarkdownView()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        view.setContentImmediately(makeMarkdownContent("Call `first()` now.", theme: view.theme))
        let first = try inlineCodeColor(in: view)
        view.setContentImmediately(makeMarkdownContent("Call `first()` now. And then `second()` as well.", theme: view.theme))
        #expect(try inlineCodeColor(in: view) === first)

        var theme = view.theme
        theme.colors.code = .systemPurple
        view.theme = theme
        view.setContentImmediately(makeMarkdownContent("Call `first()` now.", theme: theme))
        let recolored = try inlineCodeColor(in: view)
        #expect(recolored !== first && recolored.resolvedColor(with: .current).cgColor.alpha < 1)

        let row = AiMessageView()
        #expect(view.inlineDecorationCacheKey != nil && row.markdownView.defersLayoutDuringContentUpdate && row.markdownView.inlineDecorationCacheKey == view.inlineDecorationCacheKey)

        let setting = ChatMarkdownView.tiledDrawing
        defer { ChatMarkdownView.tiledDrawing = setting }
        #expect(setting == TextLabelView.TiledDrawing())
        ChatMarkdownView.tiledDrawing = .init()
        #expect(ChatMarkdownView().textLabelView.tiledDrawing == TextLabelView.TiledDrawing())
        ChatMarkdownView.tiledDrawing = nil
        #expect(ChatMarkdownView().textLabelView.tiledDrawing == nil)

        let text = (0 ..< 40).map { "Paragraph \($0) of a reply long enough to pass the threshold." }.joined(separator: "\n\n")
        func makeRow(tiled: TextLabelView.TiledDrawing?, markdown: String, height: CGFloat) -> AiMessageView {
            ChatMarkdownView.tiledDrawing = tiled
            let r = AiMessageView()
            r.frame = CGRect(x: 0, y: 0, width: 400, height: height)
            r.markdownView.setContentImmediately(makeMarkdownContent(markdown, theme: r.markdownView.theme))
            r.layoutIfNeeded()
            r.markdownView.layoutIfNeeded()
            r.markdownView.textLabelView.layoutIfNeeded()
            return r
        }
        let tiled = makeRow(tiled: .init(threshold: 300), markdown: text, height: 2400)
        #expect(tiled.markdownView.textLabelView.bounds.height > 300 && !tiled.markdownView.textLabelView.layer.needsLayout())
        tiled.updateTilesAfterListLayout()
        #expect(tiled.markdownView.textLabelView.layer.needsLayout())

        let short = makeRow(tiled: .init(threshold: 300), markdown: "One line.", height: 60)
        #expect(short.markdownView.textLabelView.bounds.height <= 300)
        short.updateTilesAfterListLayout()
        #expect(!short.markdownView.textLabelView.layer.needsLayout())

        let untiled = makeRow(tiled: nil, markdown: text, height: 2400)
        untiled.updateTilesAfterListLayout()
        #expect(!untiled.markdownView.textLabelView.layer.needsLayout())
    }

    @Test
    func selectionContains_groupSelectionAndStandaloneLabel() throws {
        func makeLabel(_ text: String, x: CGFloat, y: CGFloat, in container: UIView) -> TextLabelView {
            let label = TextLabelView()
            label.isSelectable = true
            label.attributedText = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 17)])
            label.frame = CGRect(x: x, y: y, width: 160, height: 40)
            label.preferredMaxLayoutWidth = 160
            container.addSubview(label)
            return label
        }
        func centerPoint(len: Int, in label: TextLabelView, to container: UIView) throws -> CGPoint {
            let rect = label.viewRect(fromLayoutRect: try #require(label.textLayout.rects(for: NSRange(location: 0, length: len)).first))
            return container.convert(CGPoint(x: rect.midX, y: rect.midY), from: label)
        }

        try withWindow(size: CGSize(width: 400, height: 400)) { _, root in
            let first = makeLabel("Alpha", x: 20, y: 20, in: root.view), second = makeLabel("Beta", x: 200, y: 20, in: root.view)
            let group = TextSelectionGroup(labels: [first, second])
            root.view.layoutIfNeeded()
            group.selectAll()
            let point = try centerPoint(len: 4, in: second, to: root.view)
            #expect(group.selectedSegments.count == 2 && first.selectionContains(point, from: root.view) && second.selectionContains(point, from: root.view) && !first.selectionContains(CGPoint(x: 200, y: 300), from: root.view))
            withExtendedLifetime(group) {}
        }
        try withWindow(size: CGSize(width: 400, height: 400)) { _, root in
            let label = makeLabel("Gamma", x: 20, y: 100, in: root.view), other = makeLabel("Delta", x: 200, y: 100, in: root.view)
            root.view.layoutIfNeeded()
            label.selectionRange = NSRange(location: 0, length: 5)
            other.selectionRange = NSRange(location: 0, length: 5)
            let point = try centerPoint(len: 5, in: other, to: root.view)
            #expect(!label.selectionContains(point, from: root.view) && other.selectionContains(point, from: root.view))
        }
    }
}
