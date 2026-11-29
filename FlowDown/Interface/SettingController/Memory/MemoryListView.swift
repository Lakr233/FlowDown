//
//  MemoryListView.swift
//  FlowDown
//
//  Created by Alan Ye on 8/14/25.
//

import AlertController
import SnapKit
import Storage
import UIKit

/// The stored memories on the Memory page: a search field over the list.
/// The list is as tall as its rows and does not scroll by itself, so the
/// page scrolls as one.
final class MemoryListView: UIView {
    /// Presents the editor, alerts and share sheets.
    weak var presenter: UIViewController?

    private let contentStack = UIStackView()
    private let searchField = UISearchTextField()
    private let tableView = ContentSizedTableView(frame: .zero, style: .plain)
    private let emptyLabel = UILabel()
    private var emptyLabelContainer: UIView?
    private var memories: [Memory] = []
    private var filteredMemories: [Memory] = []
    private var searchTask: Task<Void, Never>?

    private var searchQuery: String {
        searchField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var isSearching: Bool {
        !searchQuery.isEmpty
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    private func setupUI() {
        searchField.placeholder = String(localized: "Search memories...")
        searchField.returnKeyType = .search
        searchField.addTarget(self, action: #selector(searchTextChanged), for: .editingChanged)
        searchField.addTarget(self, action: #selector(searchReturnTapped), for: .editingDidEndOnExit)

        tableView.delegate = self
        tableView.dataSource = self
        tableView.backgroundColor = .clear
        tableView.isScrollEnabled = false
        tableView.separatorStyle = .singleLine
        tableView.separatorColor = SeparatorView.color
        tableView.separatorInset = .init(top: 0, left: 20, bottom: 0, right: 20)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 72
        tableView.register(MemoryCell.self, forCellReuseIdentifier: MemoryCell.identifier)

        emptyLabel.text = String(localized: "No Memories")
        emptyLabel.font = .preferredFont(forTextStyle: .footnote)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0

        contentStack.axis = .vertical
        contentStack.spacing = 0
        addSubview(contentStack)
        contentStack.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        // The field's edges line up with the memory text below, 20 points in.
        contentStack.addArrangedSubviewWithMargin(searchField) {
            $0.top = 0
            $0.bottom = 12
        }
        contentStack.addArrangedSubview(tableView)
        let emptyContainer = contentStack.addArrangedSubviewWithMargin(emptyLabel) {
            $0.top = 8
            $0.bottom = 8
        }
        emptyContainer.isHidden = true
        emptyLabelContainer = emptyContainer
    }

    // MARK: - Loading

    /// Reads the memories again and shows them, filtered by the search text.
    func reload() {
        Task {
            let loaded: [Memory]
            do {
                loaded = try await MemoryStore.shared.getAllMemoriesAsync()
            } catch {
                Logger.database.errorFile("MemoryListView load memories error: \(error)")
                loaded = []
            }
            await MainActor.run {
                self.memories = loaded
                if self.isSearching {
                    self.searchMemories(query: self.searchQuery)
                } else {
                    self.filteredMemories = loaded
                    self.reloadTable()
                }
            }
        }
    }

    private func searchMemories(query: String) {
        searchTask?.cancel()
        searchTask = Task {
            let results: [Memory]
            do {
                results = try await MemoryStore.shared.searchMemories(query: query, limit: 50)
            } catch {
                Logger.database.errorFile("MemoryListView search memories error: \(error)")
                results = []
            }
            await MainActor.run {
                // A later keystroke started its own search.
                guard self.searchQuery == query else { return }
                self.filteredMemories = results
                self.reloadTable()
            }
        }
    }

    private func reloadTable() {
        tableView.reloadData()
        updateEmptyState()
    }

    private func updateEmptyState() {
        emptyLabelContainer?.isHidden = !currentMemories().isEmpty
    }

    private func currentMemories() -> [Memory] {
        isSearching ? filteredMemories : memories
    }

    @objc private func searchTextChanged() {
        if isSearching {
            searchMemories(query: searchQuery)
        } else {
            searchTask?.cancel()
            filteredMemories = memories
            reloadTable()
        }
    }

    @objc private func searchReturnTapped() {
        searchField.resignFirstResponder()
    }

    // MARK: - Editing

    /// Stores an untitled memory and opens it in the editor.
    func addMemory() {
        Task {
            do {
                let placeholder = String(localized: "Untitled")
                let createdMemory = try await MemoryStore.shared.storeAsync(content: placeholder)
                let refreshedMemories = try await MemoryStore.shared.getAllMemoriesAsync()
                await MainActor.run {
                    self.searchTask?.cancel()
                    self.searchField.text = nil
                    self.memories = refreshedMemories
                    self.filteredMemories = refreshedMemories
                    self.reloadTable()
                    self.presentEditor(for: createdMemory)
                }
            } catch {
                await MainActor.run {
                    self.presentError(message: .init(error.localizedDescription))
                }
            }
        }
    }

    private func deleteMemory(at indexPath: IndexPath) {
        let memory = currentMemories()[indexPath.row]

        Task {
            do {
                try await MemoryStore.shared.deleteMemoryAsync(id: memory.id)
                await MainActor.run {
                    // The row may have moved while the delete ran.
                    let currentIndexPath = self.indexPath(for: memory)
                    self.filteredMemories.removeAll { $0.id == memory.id }
                    self.memories.removeAll { $0.id == memory.id }
                    if let currentIndexPath {
                        self.tableView.deleteRows(at: [currentIndexPath], with: .fade)
                    } else {
                        self.tableView.reloadData()
                    }
                    self.updateEmptyState()
                }
            } catch {
                await MainActor.run {
                    self.presentError(
                        message: "Failed to delete memory: \(error.localizedDescription)",
                    )
                }
            }
        }
    }

    private func presentEditor(for memory: Memory) {
        let controller = TextEditorContentController()
        controller.title = String(localized: "Memory")
        controller.text = memory.content
        controller.callback = { [weak self] text in
            guard let self else { return }
            Task {
                do {
                    try await MemoryStore.shared.updateMemoryAsync(id: memory.id, newContent: text)
                    await MainActor.run { self.reload() }
                } catch {
                    await MainActor.run {
                        self.presentError(
                            message: "Failed to update memory: \(error.localizedDescription)",
                        )
                    }
                }
            }
        }
        // Coming back to the page should not bring the keyboard back up.
        searchField.resignFirstResponder()
        presenter?.navigationController?.pushViewController(controller, animated: true)
    }

    private func indexPath(for memory: Memory) -> IndexPath? {
        guard let row = currentMemories().firstIndex(where: { $0.id == memory.id }) else { return nil }
        return IndexPath(row: row, section: 0)
    }

    private func presentError(message: String.LocalizationValue) {
        let alert = AlertViewController(
            title: "Error",
            message: message,
        ) { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) {
                context.dispose()
            }
        }
        presenter?.present(alert, animated: true)
    }
}

// MARK: - UITableViewDataSource

extension MemoryListView: UITableViewDataSource {
    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        currentMemories().count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MemoryCell.identifier, for: indexPath) as! MemoryCell
        let memory = currentMemories()[indexPath.row]
        cell.configure(with: memory)
        return cell
    }
}

// MARK: - UITableViewDelegate

extension MemoryListView: UITableViewDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let memory = currentMemories()[indexPath.row]
        presentEditor(for: memory)
    }

    func tableView(
        _: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath,
    ) -> UISwipeActionsConfiguration? {
        let delete = UIContextualAction(style: .destructive, title: "") { [weak self] _, _, completion in
            self?.deleteMemory(at: indexPath)
            completion(true)
        }
        delete.image = UIImage(systemName: "trash")

        let configuration = UISwipeActionsConfiguration(actions: [delete])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    func tableView(
        _ tableView: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        let memory = currentMemories()[indexPath.row]
        return UIContextMenuConfiguration(
            identifier: memory.id as NSString,
            previewProvider: { nil },
        ) { [weak self, weak tableView] _ in
            guard let self else { return nil }
            let editAction = UIAction(title: String(localized: "Edit"), image: UIImage(systemName: "square.and.pencil")) { _ in
                self.presentEditor(for: memory)
            }

            let copyAction = UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = memory.content
            }

            let shareAction = UIAction(title: String(localized: "Share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                guard let self else { return }
                let anchor: UIView = self.indexPath(for: memory)
                    .flatMap { tableView?.cellForRow(at: $0) } ?? self
                DisposableExporter(data: Data(memory.content.utf8), pathExtension: "txt").run(anchor: anchor, mode: .text)
            }

            let deleteAction = UIAction(title: String(localized: "Delete"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self else { return }
                if let currentIndexPath = self.indexPath(for: memory) {
                    deleteMemory(at: currentIndexPath)
                }
            }

            return UIMenu(children: [editAction, copyAction, shareAction, deleteAction])
        }
    }

    func tableView(
        _: UITableView,
        willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
        animator: UIContextMenuInteractionCommitAnimating,
    ) {
        guard let identifier = configuration.identifier as? NSString else { return }
        let memoryId = identifier as String
        animator.addCompletion { [weak self] in
            guard let self else { return }
            if let memory = memories.first(where: { $0.id == memoryId }) {
                presentEditor(for: memory)
            }
        }
    }
}

// MARK: - ContentSizedTableView

/// A table as tall as its rows, for a list inside a page that scrolls.
private final class ContentSizedTableView: UITableView {
    override var contentSize: CGSize {
        didSet {
            guard contentSize.height != oldValue.height else { return }
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: contentSize.height)
    }
}

// MARK: - MemoryCell

class MemoryCell: UITableViewCell {
    static let identifier = "MemoryCell"

    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let stackView = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        backgroundColor = .clear
        selectionStyle = .default

        stackView.axis = .vertical
        stackView.spacing = 6
        stackView.alignment = .leading

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 0

        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0

        stackView.addArrangedSubview(titleLabel)
        stackView.addArrangedSubview(detailLabel)

        contentView.addSubview(stackView)
        stackView.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(UIEdgeInsets(top: 12, left: 20, bottom: 12, right: 20))
        }

        let selectionBackground = UIView()
        selectionBackground.backgroundColor = UIColor.secondarySystemGroupedBackground
        selectedBackgroundView = selectionBackground
    }

    func configure(with memory: Memory) {
        titleLabel.text = memory.content

        var detailComponents: [String] = [Self.dateFormatter.string(from: memory.creation)]

        if let conversationId = memory.conversationId, !conversationId.isEmpty {
            detailComponents.append(String(localized: "Conversation: \(conversationId)"))
        }

        detailLabel.text = detailComponents.joined(separator: "\n")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        preservesSuperviewLayoutMargins = false
        separatorInset = UIEdgeInsets.zero
        layoutMargins = UIEdgeInsets.zero
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
