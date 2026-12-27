import Foundation
import Litext
import Storage
import UIKit

struct ToolCallDetail: Equatable {
    struct Section: Equatable {
        /// The argument's key as the model sent it; nil for the result and for arguments that are not an object.
        var key: String? = nil
        /// The label shown above the value.
        let name: String?
        let value: String
    }
    let sections: [Section]

    init(arguments: String, result: String, title: String) {
        let decoded = arguments.isEmpty
            ? [:] : (try? JSONSerialization.jsonObject(with: Data(arguments.utf8), options: [.fragmentsAllowed])) as? [String: Any]
        var sections = decoded.map { dict in
            dict.filter { !($0.value is NSNull) && !($0.key == ModelToolReason.key && ($0.value as? String) == title) }
                .map { Section(key: $0.key, name: Self.label(for: $0.key), value: Self.text(of: $0.value)) }
                .sorted(by: Self.precedes)
        } ?? [Section(name: nil, value: arguments)]
        if !result.isEmpty { sections.append(Section(name: String(localized: "Result"), value: result)) }
        self.sections = sections
    }

    /// The reason every call carries reads as the model's reason, and `flowdown_script`'s own arguments take the labels
    /// its approval card uses, so nothing calls the code a script; other keys show as the model sent them.
    static func label(for key: String) -> String {
        switch key {
        case ModelToolReason.key: String(localized: "Model’s Reason")
        case "script", "timeout": ToolArgumentLabel.text(for: key)
        default: key
        }
    }

    static func text(of value: Any) -> String {
        if let string = value as? String { return string }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func precedes(_ first: Section, _ second: Section) -> Bool {
        func rank(_ s: Section) -> Int { s.key == ModelToolReason.key ? 0 : (s.value.contains("\n") ? 2 : 1) }
        let ranks = (rank(first), rank(second))
        return ranks.0 == ranks.1 ? (first.key ?? first.name ?? "") < (second.key ?? second.name ?? "") : ranks.0 < ranks.1
    }
}

@MainActor
enum TraceBody {
    struct Call: Hashable {
        let title: String
        let arguments: String
        let result: String
        nonisolated var detail: ToolCallDetail { ToolCallDetail(arguments: arguments, result: result, title: title) }
    }
    struct Key: Hashable {
        let source: String
        let call: Call?
        var size: UIContentSizeCategory = .unspecified
    }
    private struct Measure: Hashable {
        let key: Key
        let width: CGFloat
    }

    private static var texts = BoundedCache<Key, NSAttributedString>(capacity: 64)
    private static var heights = BoundedCache<Measure, CGFloat>(capacity: 256)
    private static let sizing = TextLabelView()

    static func text(for key: Key) -> NSAttributedString { texts.value(for: key) { build(key) } }

    static func height(for key: Key, width: CGFloat) -> CGFloat {
        heights.value(for: Measure(key: key, width: width)) {
            sizing.attributedText = text(for: key)
            return ceil(sizing.sizeThatFits(CGSize(width: width, height: 0)).height)
        }
    }

    private static func build(_ key: Key) -> NSAttributedString {
        let body: [NSAttributedString.Key: Any] = [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label]
        guard let call = key.call else { return NSAttributedString(string: key.source, attributes: body) }
        let name: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold),
            .foregroundColor: UIColor.secondaryLabel,
        ]
        let result = NSMutableAttributedString()
        for (index, section) in call.detail.sections.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n\n", attributes: body)) }
            if let label = section.name { result.append(NSAttributedString(string: label + "\n", attributes: name)) }
            result.append(NSAttributedString(string: section.value, attributes: body))
        }
        return result
    }
}

struct TraceSearch: Hashable {
    let queries: [String]
    let status: String
    let sources: [Message.WebSearchStatus.SearchResult]
}

struct TraceStep: Hashable {
    static let excerptLength = 160
    let id: String
    let title: String
    let subtitle: String
    let body: TraceBody.Key?
    let search: TraceSearch?
    var hasDetail: Bool { body != nil || search != nil }

    init(_ step: MessageListView.ActivitySummary.Step, arguments: String?) {
        id = step.id
        switch step {
        case let .thought(_, text):
            title = String(localized: "Thoughts")
            subtitle = Self.excerpt(text)
            body = text.isEmpty ? nil : .init(source: text, call: nil)
            search = nil
        case let .tool(_, status):
            let call = TraceBody.Call(title: status.name, arguments: arguments ?? "", result: status.message.trimmingCharacters(in: .whitespacesAndNewlines))
            let detail = call.detail
            title = status.name
            subtitle = Self.excerpt(Self.callLine(detail))
            body = detail.sections.isEmpty ? nil : .init(source: "", call: call)
            search = nil
        case let .webSearch(_, status, isInterrupted):
            title = String(localized: "Web Search")
            subtitle = Self.excerpt(status.traceLine(isInterrupted: isInterrupted))
            body = nil
            search = status.queries.isEmpty && status.searchResults.isEmpty
                ? nil : TraceSearch(queries: status.queries, status: status.statusText(isInterrupted: isInterrupted), sources: status.searchResults)
        }
    }

    static func excerpt(_ text: String) -> String {
        var line = ""
        var length = 0
        var spaced = false
        for character in text {
            guard !character.isWhitespace else {
                spaced = length > 0
                continue
            }
            let added = spaced ? 2 : 1
            guard length + added <= excerptLength else { return line + "…" }
            if spaced { line.append(" ") }
            line.append(character)
            length += added
            spaced = false
        }
        return line
    }

    private static func callLine(_ detail: ToolCallDetail) -> String {
        var values: [String: String] = [:]
        for section in detail.sections {
            if let name = section.key ?? section.name, values[name] == nil { values[name] = section.value }
        }
        return ["reason", "command", "script", "path", "url", "query", "pattern", String(localized: "Result")]
            .lazy.compactMap { values[$0] }
            .first { !$0.allSatisfy(\.isWhitespace) } ?? detail.sections.first?.value ?? ""
    }
}

final class TraceController: UITableViewController {
    private static let cellIdentifier = "Step"
    let summaryID: String
    private let arguments: (Message.ID) -> String?
    private var summary: MessageListView.ActivitySummary
    private var shown: [String: (step: MessageListView.ActivitySummary.Step, row: TraceStep)] = [:]

    private lazy var dataSource = UITableViewDiffableDataSource<Int, String>(tableView: tableView) { [weak self] table, indexPath, id in
        let cell = table.dequeueReusableCell(withIdentifier: Self.cellIdentifier, for: indexPath)
        guard let row = self?.shown[id]?.row else { return cell }
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.textProperties.numberOfLines = 1
        content.secondaryText = row.subtitle.isEmpty ? nil : row.subtitle
        content.secondaryTextProperties.numberOfLines = 1
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = row.hasDetail ? .disclosureIndicator : .none
        cell.selectionStyle = row.hasDetail ? .default : .none
        return cell
    }

    init(summary: MessageListView.ActivitySummary, arguments: @escaping (Message.ID) -> String?) {
        self.summary = summary
        summaryID = summary.id
        self.arguments = arguments
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Trace")
        navigationItem.backButtonDisplayMode = .minimal
        tableView.backgroundColor = .systemGroupedBackground
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.cellIdentifier)
        show(summary)
    }

    func show(_ summary: MessageListView.ActivitySummary) {
        self.summary = summary
        guard isViewLoaded else { return }
        var shown: [String: (step: MessageListView.ActivitySummary.Step, row: TraceStep)] = [:]
        var changed: [String] = []
        var ids: [String] = []
        for step in summary.steps where shown[step.id] == nil {
            let row: TraceStep
            if let known = self.shown[step.id], known.step == step {
                row = known.row
            } else {
                let args: String? = if case let .tool(messageID, _) = step { arguments(messageID) } else { nil }
                row = TraceStep(step, arguments: args)
                if self.shown[step.id] != nil { changed.append(step.id) }
            }
            shown[step.id] = (step, row)
            ids.append(step.id)
        }
        self.shown = shown
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids)
        snapshot.reconfigureItems(changed)
        dataSource.apply(snapshot, animatingDifferences: view.window != nil)
        for page in navigationController?.viewControllers ?? [] {
            if let page = page as? TraceStepController, let row = shown[page.stepID]?.row { page.show(row.body) }
            else if let page = page as? TraceSearchController, let search = shown[page.stepID]?.row.search { page.show(search) }
        }
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath).flatMap { shown[$0]?.row.hasDetail } == true
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath), let row = shown[id]?.row, row.hasDetail else { return }
        let page: UIViewController = row.search.map { TraceSearchController(stepID: id, search: $0, title: row.title) }
            ?? TraceStepController(stepID: id, body: row.body, title: row.title)
        navigationController?.pushViewController(page, animated: true)
    }
}

final class TraceSearchController: UITableViewController {
    private static let cellIdentifier = "Row"
    let stepID: String
    private(set) var search: TraceSearch
    private var pendingSearch: TraceSearch?

    private(set) lazy var menuHost: MenuHost = MenuHost.makeTraceSearchHost(viewController: self) { [weak self] ref in
        guard let self else { return nil }
        if let indexPath = indexPath(for: MenuItemID.traceSource(ref.id)),
           let cell = tableView.cellForRow(at: indexPath)
        {
            return cell
        }
        return tableView
    }

    init(stepID: String, search: TraceSearch, title: String) {
        self.stepID = stepID
        self.search = search
        super.init(style: .insetGrouped)
        self.title = title
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = .systemGroupedBackground
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.cellIdentifier)
    }

    func show(_ search: TraceSearch) {
        if menuHost.isShowingContextMenu {
            pendingSearch = search
            let sourceURLs = Set(search.sources.map(\.url.absoluteString))
            menuHost.dismissContextMenu(in: tableView) { itemID in
                sourceURLs.contains(itemID.payload)
            }
            menuHost.afterContextMenuCloses { [weak self] in
                guard let self, let pending = pendingSearch else { return }
                pendingSearch = nil
                applySearch(pending)
            }
            return
        }
        pendingSearch = nil
        applySearch(search)
    }

    private func applySearch(_ search: TraceSearch) {
        guard search != self.search else { return }
        self.search = search
        if isViewLoaded { tableView.reloadData() }
    }

    override func numberOfSections(in _: UITableView) -> Int { 2 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? search.queries.count : search.sources.count }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 && !search.sources.isEmpty ? String(localized: "Web Search Results") : nil
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? { section == 0 ? search.status : nil }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.cellIdentifier, for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        if let source = source(at: indexPath) {
            content.text = source.title.isEmpty ? source.url.absoluteString : source.title
            content.textProperties.numberOfLines = 2
            content.textProperties.color = .accent
            content.secondaryText = source.url.host ?? source.url.absoluteString
            content.secondaryTextProperties.numberOfLines = 1
            content.secondaryTextProperties.color = .secondaryLabel
            cell.selectionStyle = .default
            cell.accessibilityTraits = .link
            let ref = traceSourceRef(for: source)
            cell.accessibilityCustomActions = menuHost.accessibilityCustomActions(
                for: .traceSearchSource(ref),
                facts: MenuFacts(),
                excludingPrimary: .viewTraceSource,
            )
        } else {
            content.text = search.queries[indexPath.row]
            cell.selectionStyle = .none
            cell.accessibilityTraits = .staticText
            cell.accessibilityCustomActions = nil
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool { source(at: indexPath) != nil }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if let source = source(at: indexPath), source.url.isWebLink { Indicator.present(source.url, referencedView: tableView) }
    }

    override func tableView(
        _: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let source = source(at: indexPath) else { return nil }
        let ref = traceSourceRef(for: source)
        return menuHost.contextMenuConfiguration(
            for: .traceSearchSource(ref),
            id: MenuItemID.traceSource(ref.id),
            facts: { MenuFacts() },
        )
    }

    override func tableView(
        _ tableView: UITableView,
        previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration,
    ) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    override func tableView(
        _ tableView: UITableView,
        previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration,
    ) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    override func tableView(
        _: UITableView,
        willDisplayContextMenu configuration: UIContextMenuConfiguration,
        animator _: (any UIContextMenuInteractionAnimating)?,
    ) {
        menuHost.contextMenuWillDisplay(identifier: MenuItemID(identifier: configuration.identifier))
    }

    override func tableView(
        _: UITableView,
        willEndContextMenuInteraction _: UIContextMenuConfiguration,
        animator _: (any UIContextMenuInteractionAnimating)?,
    ) {
        menuHost.contextMenuWillEnd()
    }

    private func traceSourceRef(for source: Message.WebSearchStatus.SearchResult) -> MenuTraceSourceRef {
        // Only web addresses open; anything else could route back into this or another app.
        MenuTraceSourceRef(
            id: source.url.absoluteString,
            host: source.url.host ?? "",
            urlString: source.url.absoluteString,
            opensInBrowser: source.url.isWebLink,
        )
    }

    private func indexPath(for itemID: MenuItemID) -> IndexPath? {
        guard itemID.kind == "traceSource",
              let row = search.sources.firstIndex(where: { $0.url.absoluteString == itemID.payload })
        else { return nil }
        return IndexPath(row: row, section: 1)
    }

    private func source(at indexPath: IndexPath) -> Message.WebSearchStatus.SearchResult? {
        guard indexPath.section == 1, search.sources.indices.contains(indexPath.row) else { return nil }
        return search.sources[indexPath.row]
    }
}

final class TraceStepController: UIViewController, TextLabelViewDelegate {
    private static let padding: CGFloat = 16
    let stepID: String
    private let scrollView = UIScrollView().with { $0.alwaysBounceVertical = true }
    private let body = TextLabelView().with {
        $0.isSelectable = true
        $0.isAccessibilityElement = true
        $0.accessibilityTraits = .staticText
    }
    private var key: TraceBody.Key?

    init(stepID: String, body key: TraceBody.Key?, title: String) {
        self.stepID = stepID
        super.init(nibName: nil, bundle: nil)
        self.title = title
        body.delegate = self
        show(key)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        scrollView.addSubview(body)
        view.addSubview(scrollView)
        setContentScrollView(scrollView)
    }

    func show(_ key: TraceBody.Key?) {
        var key = key
        key?.size = UIApplication.shared.preferredContentSizeCategory
        guard key != self.key else { return }
        self.key = key
        body.clearSelection()
        body.attributedText = key.map(TraceBody.text) ?? NSAttributedString()
        body.accessibilityLabel = body.attributedText.string
        viewIfLoaded?.setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if let key, key.size != UIApplication.shared.preferredContentSizeCategory { show(key) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let readable = view.readableContentGuide.layoutFrame
        guard readable.width > 0 else { return }
        let height = key.map { TraceBody.height(for: $0, width: readable.width) } ?? 0
        body.frame = CGRect(x: readable.minX, y: Self.padding, width: readable.width, height: height)
        scrollView.contentSize = CGSize(width: view.bounds.width, height: height + Self.padding * 2)
    }

    func textLabelView(_ label: TextLabelView, editMenuForSelection selection: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        ChatSelectionMenu.menu(for: label, selection: selection, suggestedActions: suggestedActions)
    }
}
