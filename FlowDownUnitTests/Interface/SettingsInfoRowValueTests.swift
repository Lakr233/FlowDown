import ConfigurableKit
@testable import FlowDown
import Testing
import UIKit

@MainActor
struct SettingsInfoRowValueTests {
    private let endpointDescription = "The URL endpoint for this MCP server. Most of them requires /mcp/ suffix."
    private let longEndpoint = "https://very-long-subdomain.example-company-internal.com/api/v2/mcp/servers/production"

    private struct Geometry {
        let row: ConfigurableInfoView
        let title: CGRect
        let description: CGRect
        let value: CGRect
        let valueText: CGRect
    }

    /// Lays out an info row on a settings page of the given width, like the MCP and model editors do.
    private func layout(width: CGFloat, title: String = "Endpoint", description: String? = nil, value: String, _ body: (Geometry) throws -> Void) throws {
        let page = SettingPageController(title: "Edit MCP Server")
        try withWindow(size: CGSize(width: width, height: 800), root: page) { window, _ in
            page.loadViewIfNeeded()
            let row = page.addInfoRow(icon: "link", title: .init(title), description: .init(description ?? endpointDescription), value: value)
            for _ in 0 ..< 3 {
                window.setNeedsLayout()
                window.layoutIfNeeded()
            }
            let label = try #require(row.valueLabel.titleLabel)
            try body(Geometry(
                row: row,
                title: row.titleLabel.convert(row.titleLabel.bounds, to: row),
                description: row.descriptionLabel.convert(row.descriptionLabel.bounds, to: row),
                value: row.valueLabel.convert(row.valueLabel.bounds, to: row),
                valueText: label.convert(label.bounds, to: row),
            ))
        }
    }

    private func oneLineHeight(_ row: ConfigurableInfoView) -> CGFloat {
        ceil(row.valueLabel.titleLabel?.font.lineHeight ?? 20)
    }

    @Test
    func infoRow_valueIsOneLineCutInTheMiddle() throws {
        let row = ConfigurableInfoView()
        row.configure(value: longEndpoint)
        let label = try #require(row.valueLabel.titleLabel)
        #expect(row.valuePlacement == .trailing)
        #expect(label.numberOfLines == 1 && label.lineBreakMode == .byTruncatingMiddle)
        let style = try #require(row.valueLabel.attributedTitle(for: .normal)?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.lineBreakMode == .byTruncatingMiddle && style.alignment == .right)
        #expect(row.value == longEndpoint && row.valueLabel.currentAttributedTitle?.string == longEndpoint)
        #expect(ConfigurableInfoView.titleCompressionResistance > ConfigurableInfoView.valueCompressionResistance)
        #expect(ConfigurableInfoView.valueCompressionResistance > ConfigurableInfoView.descriptionCompressionResistance)
        #expect(row.titleLabel.contentCompressionResistancePriority(for: .horizontal) == ConfigurableInfoView.titleCompressionResistance)
        #expect(row.valueLabel.contentCompressionResistancePriority(for: .horizontal) == ConfigurableInfoView.valueCompressionResistance)
        #expect(row.descriptionLabel.contentCompressionResistancePriority(for: .horizontal) == ConfigurableInfoView.descriptionCompressionResistance)
    }

    @Test(arguments: [CGFloat(300), 375, 440, 820])
    func infoRow_longValueStaysBesideTitleWithoutOverlap(width: CGFloat) throws {
        for value in ["https://wiki.airbuildhq.com/mcp", longEndpoint] {
            try layout(width: width, value: value) { g in
                let rowWidth = g.row.bounds.width
                #expect(rowWidth > 0)
                #expect(g.row.valueArrangement == .besideTitle && g.row.axis == .horizontal)
                #expect(g.valueText.height <= oneLineHeight(g.row) + 2, "value wraps at \(width): \(g.value)")
                #expect(g.value.width <= rowWidth / 2 + 0.5)
                #expect(abs(g.value.maxX - rowWidth) < 0.5)
                #expect(!g.value.intersects(g.title) && !g.value.intersects(g.description), "value overlaps at \(width)")
                #expect(g.description.maxX <= g.value.minX && g.title.maxX <= g.value.minX)
                #expect(g.description.maxY <= g.row.bounds.height + 0.5 && g.value.maxY <= g.row.bounds.height + 0.5)
                #expect(g.row.titleLabel.bounds.width >= g.row.titleLabel.intrinsicContentSize.width - 0.5, "title cut at \(width)")
            }
        }
        try layout(width: width, value: longEndpoint) { g in
            #expect(g.row.isValueTruncated)
        }
    }

    @Test(arguments: [CGFloat(300), 375, 440])
    func infoRow_shortValueShowsInFull(width: CGFloat) throws {
        for value in ["HTTP", "No Headers", "Not Required", "Configured"] {
            try layout(width: width, value: value) { g in
                let textWidth = ceil(g.row.valueLabel.currentAttributedTitle?.size().width ?? 0)
                #expect(!g.row.isValueTruncated)
                #expect(g.valueText.width >= textWidth - 0.5, "\(value) cut at \(width)")
                #expect(g.valueText.height <= oneLineHeight(g.row) + 2)
                #expect(abs(g.value.maxX - g.row.bounds.width) < 0.5)
                #expect(!g.value.intersects(g.title) && !g.value.intersects(g.description))
            }
        }
    }

    @Test
    func infoRow_titleWinsOverLongValue() throws {
        try layout(width: 375, title: "Authorization (Optional)", description: "This token is sent as a Bearer credential in the Authorization header.", value: longEndpoint) { g in
            #expect(g.row.titleLabel.bounds.width >= g.row.titleLabel.intrinsicContentSize.width - 0.5)
            #expect(!g.value.intersects(g.title) && g.title.maxX <= g.value.minX)
            #expect(g.row.isValueTruncated && g.valueText.height <= oneLineHeight(g.row) + 2)
            #expect(g.value.width < g.row.bounds.width / 2)
        }
    }

    @Test
    func infoRow_tapRunsRowActionWhenSet() {
        var tapped = 0
        let row = ConfigurableInfoView().setTapBlock { _ in tapped += 1 }
        row.configure(value: longEndpoint)
        row.valueLabel.sendActions(for: .touchUpInside)
        #expect(tapped == 1)
    }
}
