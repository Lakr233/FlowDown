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

    private var isSearching: Bool {
        searchController.isActive && !(searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var displayLines: [LogLine] { isSearching ? filteredLines : allLines }

    struct LogLine {
        let timestamp: String
        let level: LogLevel
        let category: String
        let message: String
        let fullText: String

        init(from line: String) {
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
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: String(localized: "More Actions"), image: UIImage(systemName: "ellipsis"), menu: createMenu())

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

    private func createMenu() -> UIMenu {
        let check = UIImage(systemName: "checkmark")
        let levelMenu = UIMenu(title: String(localized: "Filter by Level"), image: UIImage(systemName: "slider.horizontal.3"), children: [LogLevel.debug, .info, .error].map { level in
            UIAction(title: level.rawValue, image: selectedLevels.contains(level) ? check : nil) { [weak self] _ in
                if let self { toggle(level, in: \.selectedLevels) }
            }
        })

        var catActions: [UIAction] = []
        if !allCategories.isEmpty {
            catActions.append(menuAction("All Categories", icon: selectedCategories.isEmpty ? "checkmark" : nil) { [weak self] in
                self?.selectedCategories.removeAll()
                self?.reload()
            })
            catActions += allCategories.sorted().map { category in
                UIAction(title: category, image: selectedCategories.contains(category) ? check : nil) { [weak self] _ in
                    if let self { toggle(category, in: \.selectedCategories) }
                }
            }
        }
        let catMenu = UIMenu(
            title: String(localized: "Filter by Category"), image: UIImage(systemName: "tag"),
            children: catActions.isEmpty ? [menuAction("No categories") {}] : catActions,
        )

        return UIMenu(children: [
            levelMenu,
            catMenu,
            inlineMenu([menuAction("Refresh", icon: "arrow.clockwise") { [weak self] in self?.reload() }]),
            inlineMenu([
                menuAction("Share", icon: "square.and.arrow.up") { [weak self] in self?.shareLog() },
                menuAction("Clear", icon: "trash", attributes: .destructive) { [weak self] in self?.clearLog() },
            ]),
        ])
    }

    private func toggle<T: Hashable>(_ value: T, in keyPath: ReferenceWritableKeyPath<LogViewerController, Set<T>>) {
        if self[keyPath: keyPath].remove(value) == nil { self[keyPath: keyPath].insert(value) }
        reload()
    }

    private func reload() {
        let lines = LogStore.shared.readTail().split(separator: "\n", omittingEmptySubsequences: true).map { LogLine(from: String($0)) }
        allCategories = Set(lines.map(\.category))
        allLines = lines.filter { selectedLevels.contains($0.level) && (selectedCategories.isEmpty || selectedCategories.contains($0.category)) }
        tableView.reloadData()
        navigationItem.rightBarButtonItem?.menu = createMenu()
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
        return cell
    }

    func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        let logLine = displayLines[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                menuAction("Copy", icon: "doc.on.doc") { UIPasteboard.general.string = logLine.fullText },
                menuAction("Copy Message", icon: "text.quote") { UIPasteboard.general.string = logLine.message },
            ])
        }
    }
}
