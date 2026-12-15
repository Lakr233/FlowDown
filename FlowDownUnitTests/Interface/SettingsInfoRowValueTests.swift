import Combine
import ConfigurableKit
@testable import FlowDown
import Storage
import Testing
import UIKit

@Suite(.globalAppState)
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

    // MARK: - Model editors

    private func infoRows(in view: UIView) -> [ConfigurableInfoView] {
        view.subviews.flatMap { ($0 as? ConfigurableInfoView).map { [$0] } ?? infoRows(in: $0) }
    }

    /// Lays out a settings page and checks every value row on it: one line, beside the
    /// title, never over the title or the explanation. Returns the rows by value.
    private func checkValueRows(of page: UIViewController, width: CGFloat) throws -> [String: ConfigurableInfoView] {
        try withWindow(size: CGSize(width: width, height: 2400), root: page) { window, _ in
            page.loadViewIfNeeded()
            for _ in 0 ..< 3 {
                window.setNeedsLayout()
                window.layoutIfNeeded()
            }
            let rows = infoRows(in: page.view)
            #expect(!rows.isEmpty)
            for row in rows where !row.isHidden && row.bounds.width > 0 {
                let label = try #require(row.valueLabel.titleLabel)
                let value = row.valueLabel.convert(row.valueLabel.bounds, to: row)
                let text = label.convert(label.bounds, to: row)
                let title = row.titleLabel.convert(row.titleLabel.bounds, to: row)
                let description = row.descriptionLabel.convert(row.descriptionLabel.bounds, to: row)
                let name = row.titleLabel.text ?? ""
                #expect(text.height <= oneLineHeight(row) + 2, "\(name) value wraps at \(width)")
                #expect(!value.intersects(title) && title.maxX <= value.minX, "\(name) value overlaps its title at \(width)")
                #expect(row.descriptionLabel.isHidden || (!value.intersects(description) && description.maxX <= value.minX), "\(name) value overlaps its explanation at \(width)")
                #expect(value.width <= row.bounds.width / 2 + 0.5 && abs(value.maxX - row.bounds.width) < 0.5)
                #expect(row.titleLabel.bounds.width >= row.titleLabel.intrinsicContentSize.width - 0.5, "\(name) title cut at \(width)")
            }
            return Dictionary(rows.map { ($0.value, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    @Test(arguments: [CGFloat(375), 440])
    func cloudModelEditor_longValuesStayOnOneLine(width: CGFloat) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let endpoint = "https://api.example-company-internal-gateway.invalid/openai/deployments/production-east/v1/chat/completions"
        let modelID = "accounts/example-org/models/deepseek-v4p1-flash-long-context-instruct-preview"
        let name = "DeepSeek V4.1 Flash (Production East, Long Context Preview)"
        let model = CloudModel(deviceId: Storage.deviceId, model_identifier: modelID, model_list_endpoint: "", endpoint: endpoint, headers: [:], name: name)
        ModelManager.shared.insertCloudModel(model)
        defer { ModelManager.shared.removeCloudModel(identifier: model.id) }

        let rows = try checkValueRows(of: CloudModelEditorController(identifier: model.id), width: width)
        for value in [endpoint, modelID, name] {
            let row = try #require(rows[value], "missing row for \(value)")
            #expect(row.isValueTruncated, "\(value) should be cut in the middle at \(width)")
        }
        let context = try #require(rows[ModelContextLength.medium_64k.title])
        #expect(!context.isValueTruncated)
    }

    @Test(arguments: [CGFloat(375), 440])
    func localModelEditor_longIdentifierStaysOnOneLine(width: CGFloat) throws {
        let identifier = "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit-DWQ-lr9e8-long-context-preview"
        let model = LocalModel(model_identifier: identifier, downloaded: Date(timeIntervalSince1970: 1_800_000_000), size: 17_179_869_184, capabilities: [.tool])
        let original = ModelManager.shared.localModels.value
        ModelManager.shared.localModels.send(original + [model])
        defer { ModelManager.shared.localModels.send(original) }

        let rows = try checkValueRows(of: LocalModelEditorController(identifier: model.id), width: width)
        let identifierRow = try #require(rows[identifier])
        #expect(identifierRow.isValueTruncated)
        let sizeRow = try #require(rows[ByteCountFormatter.string(fromByteCount: Int64(model.size), countStyle: .file)])
        #expect(!sizeRow.isValueTruncated)
    }
}
