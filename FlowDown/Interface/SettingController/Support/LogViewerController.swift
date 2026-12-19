import Storage
import UIKit

final class LogViewerController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating {
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var searchController: UISearchController!
    private var allLines: [LogLine] = []
    private var filteredLines: [LogLine] = []
    private var selectedLevels: Set<LogLevel> = [.debug, .info, .error]
    private var selectedCategories: Set<String> = []
    private var allCategories: Set<String> = []
    private var hasStoredLogs = false
    private var hasPendingReload = false

    lazy var pageMenuHost = MenuHost.makeLogViewerHost(
        viewController: self,
        onToggleLevel: { [weak self] level in self?.toggle(level, in: \.selectedLevels) },
        onToggleCategory: { [weak self] category in
            guard let self else { return }
            if let category {
                toggle(category, in: \.selectedCategories)
            } else {
                selectedCategories.removeAll()
                reload()
            }
        },
        onRefresh: { [weak self] in self?.reload() },
        onShare: { [weak self] in self?.shareLog() },
        onClear: { [weak self] in self?.clearLog() },
    )

    lazy var entryMenuHost = MenuHost.makeLogEntryHost(viewController: self) { [weak self] id in
        guard let self, let line = displayLines.first(where: { $0.id == id }) else { return nil }
        return (fullText: line.fullText, message: line.message)
    }

    private var isSearching: Bool {
        searchController.isActive && !(searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var displayLines: [LogLine] { isSearching ? filteredLines : allLines }

    struct LogLine {
        let id: String
        let timestamp: String
        let level: LogLevel
        let category: String
        let message: String
        let fullText: String

        init(index: Int, from line: String) {
            let parts = line.components(separatedBy: " ")
            let brackets = CharacterSet(charactersIn: "[]")
            if parts.count >= 4, parts[0].contains("T"), parts[1].hasPrefix("["), parts[1].hasSuffix("]"), parts[2].hasPrefix("["), parts[2].hasSuffix("]") {
                timestamp = parts[0]
                level = LogLevel(rawValue: parts[1].trimmingCharacters(in: brackets)) ?? .info
                category = parts[2].trimmingCharacters(in: brackets)
                message = parts.dropFirst(3).joined(separator: " ")
            } else {
                timestamp = ""
                level = .info
                category = "System"
                message = line
            }
            id = "\(index):\(timestamp)"
            fullText = line
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Logs")
        view.backgroundColor = .systemBackground

        searchController = attachSearchController(placeholder: "Search logs...", resultsUpdater: self, stacked: false)
        definesPresentationContext = true

        // Plain item so it keeps its symbol and title in a vertical bar and overflow menu.
        navigationItem.rightBarButtonItem = MenuHost.barButtonItem(
            title: String(localized: "More Actions"),
            symbol: "ellipsis",
            priority: .standard,
            menu: pageMenuHost.barButtonMenu(
                for: .page(.logViewer),
                facts: { [weak self] in self?.logViewerFacts() ?? MenuFacts(hasLogs: false) },
            ),
        )

        tableView.dataSource = self
        tableView.delegate = self
        tableView.estimatedRowHeight = 60
        tableView.rowHeight = UITableView.automaticDimension
        tableView.separatorStyle = .singleLine
        tableView.backgroundColor = .systemBackground
        view.addSubview(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        reload()
    }

    func logViewerFacts() -> MenuFacts {
        LogMenuExecutor.factsForLogViewer(
            selectedLevels: selectedLevels,
            selectedCategories: selectedCategories,
            allCategories: allCategories,
            hasLogs: hasStoredLogs,
        )
    }

    func reloadLogs() {
        reload()
    }

    private func toggle<T: Hashable>(_ value: T, in keyPath: ReferenceWritableKeyPath<LogViewerController, Set<T>>) {
        if self[keyPath: keyPath].remove(value) == nil { self[keyPath: keyPath].insert(value) }
        reload()
    }

    private func reload() {
        if entryMenuHost.isShowingContextMenu {
            guard !hasPendingReload else { return }
            hasPendingReload = true
            entryMenuHost.afterContextMenuCloses { [weak self] in
                guard let self else { return }
                hasPendingReload = false
                reload()
            }
            return
        }

        let rawLines = LogStore.shared.readTail().split(separator: "\n", omittingEmptySubsequences: true)
        let lines = rawLines.enumerated().map { LogLine(index: $0.offset, from: String($0.element)) }
        hasStoredLogs = !lines.isEmpty
        allCategories = Set(lines.map(\.category))
        allLines = lines.filter { selectedLevels.contains($0.level) && (selectedCategories.isEmpty || selectedCategories.contains($0.category)) }
        if isSearching {
            let query = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            filteredLines = query.isEmpty ? [] : allLines.filter { $0.fullText.lowercased().contains(query) }
        }
        tableView.reloadData()
        guard !displayLines.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, !displayLines.isEmpty else { return }
            tableView.scrollToRow(at: IndexPath(row: displayLines.count - 1, section: 0), at: .bottom, animated: false)
        }
    }

    private func shareLog() {
        DisposableExporter(data: Data(LogStore.shared.readTail(maxBytes: 512 * 1024).utf8), pathExtension: "txt")
            .run(anchor: navigationItem.rightBarButtonItem, fallback: view, presenter: self, mode: .text)
    }

    private func clearLog() {
        LogStore.shared.clear()
        reload()
    }

    private func subject(for logLine: LogLine) -> MenuSubject {
        LogMenuExecutor.entrySubject(
            id: logLine.id,
            timestamp: logLine.timestamp,
            category: logLine.category,
            message: logLine.message,
        )
    }

    private func indexPath(for itemID: MenuItemID) -> IndexPath? {
        guard let row = displayLines.firstIndex(where: { $0.id == itemID.payload }) else { return nil }
        return IndexPath(row: row, section: 0)
    }

    func updateSearchResults(for searchController: UISearchController) {
        let query = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        filteredLines = query.isEmpty ? [] : allLines.filter { $0.fullText.lowercased().contains(query) }
        tableView.reloadData()
    }

    func numberOfSections(in _: UITableView) -> Int { 1 }
    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { displayLines.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "LogCell") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "LogCell")
        let logLine = displayLines[indexPath.row]
        let style: (UIColor, UIColor, UIColor) = switch logLine.level {
        case .debug: (.systemGray, .systemGray2, .systemBackground)
        case .info: (.label, .secondaryLabel, .systemBackground)
        case .error: (.systemRed, .systemRed.withAlphaComponent(0.7), .systemRed.withAlphaComponent(0.05))
        }
        cell.textLabel?.with {
            $0.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            $0.numberOfLines = 0
            $0.text = logLine.message
            $0.textColor = style.0
        }
        cell.detailTextLabel?.with {
            $0.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
            $0.numberOfLines = 2
            $0.text = [logLine.timestamp, logLine.category].filter { !$0.isEmpty }.joined(separator: "\n")
            $0.textColor = style.1
        }
        cell.backgroundColor = style.2
        cell.selectionStyle = .none
        cell.accessibilityCustomActions = entryMenuHost.accessibilityCustomActions(for: subject(for: logLine), facts: MenuFacts())
        return cell
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard displayLines.indices.contains(indexPath.row) else { return nil }
        let logLine = displayLines[indexPath.row]
        return entryMenuHost.contextMenuConfiguration(
            for: subject(for: logLine),
            id: .logEntry(logLine.id),
            facts: { MenuFacts() },
        )
    }

    func tableView(_ tableView: UITableView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func tableView(_ tableView: UITableView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: configuration, in: tableView) { [weak self] itemID in
            self?.indexPath(for: itemID)
        }
    }

    func tableView(_: UITableView, willDisplayContextMenu configuration: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        entryMenuHost.contextMenuWillDisplay(identifier: MenuItemID(identifier: configuration.identifier))
    }

    func tableView(_: UITableView, willEndContextMenuInteraction _: UIContextMenuConfiguration, animator _: (any UIContextMenuInteractionAnimating)?) {
        entryMenuHost.contextMenuWillEnd()
    }
}
