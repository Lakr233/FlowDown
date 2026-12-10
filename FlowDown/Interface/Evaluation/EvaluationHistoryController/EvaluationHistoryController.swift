import AlertController
import ConfigurableKit
import Logger
import SnapKit
import UIKit

class EvaluationHistoryController: UIViewController, UITableViewDelegate, UIDocumentPickerDelegate {
    private var sessions: [EvaluationSession] = []

    private lazy var tableView = UITableView(frame: .zero, style: .plain).with {
        $0.backgroundColor = .clear
        $0.separatorInset = .zero
        $0.delegate = self
        $0.register(HistoryCell.self, forCellReuseIdentifier: "EvaluationHistoryCell")
    }

    private lazy var dataSource = UITableViewDiffableDataSource<Int, UUID>(tableView: tableView) { [weak self] tv, indexPath, id in
        guard let self, let cell = tv.dequeueReusableCell(withIdentifier: "EvaluationHistoryCell", for: indexPath) as? HistoryCell else { return UITableViewCell() }
        if let session = sessions.first(where: { $0.id == id }) {
            cell.load(session: session, modelTitle: EvaluationUI.modelTitle(for: session.modelIdentifier))
        } else {
            cell.prepareForReuse()
        }
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Evaluation History")
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItems = [
            EvaluationUI.barButton(symbol: "trash", title: String(localized: "Delete All"), tintColor: .systemRed, target: self, action: #selector(deleteAllTapped)),
            // A symbol lets the item join a vertical bar, the title labels it in the overflow menu.
            EvaluationUI.barButton(symbol: "square.and.arrow.down", title: String(localized: "Import"), target: self, action: #selector(importTapped)),
        ]
        view.addSubview(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        loadData(animated: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadData(animated: false)
    }

    @objc private func importTapped() { EvaluationUI.presentDocumentPicker(utTypeIdentifier: "wiki.qaq.fder", delegate: self, from: self) }

    @objc private func deleteAllTapped() {
        present(AlertViewController(title: "Delete All Evaluation Sessions", message: "Are you sure you want to delete all evaluation sessions?") { [weak self] context in
            context.addAction(title: "Cancel") { context.dispose() }
            context.addAction(title: "Erase All", attribute: .accent) {
                context.dispose { [weak self] in
                    guard let self else { return }
                    do {
                        try EvaluationSessionManager.shared.deleteAll()
                        sessions.removeAll()
                        applySnapshot(animated: true)
                        Indicator.present(title: "Deleted", referencingView: view)
                    } catch {
                        Logger.app.errorFile("failed to delete all evaluation sessions: \(error)")
                        EvaluationUI.presentOKAlert(title: "Error", message: .init(error.localizedDescription), from: self)
                    }
                }
            }
        }, animated: true)
    }

    private func loadData(animated: Bool) {
        do {
            sessions = try EvaluationSessionManager.shared.listSessions()
            applySnapshot(animated: animated, reloadItems: true)
        } catch { Logger.app.errorFile("failed to load sessions: \(error)") }
    }

    private func applySnapshot(animated: Bool, reloadItems: Bool = false) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        let ids = sessions.map(\.id)
        snapshot.appendItems(ids, toSection: 0)
        if reloadItems { snapshot.reloadItems(ids) }
        dataSource.apply(snapshot, animatingDifferences: animated)
    }

    private nonisolated static func decodeSessions(from data: Data) throws -> [EvaluationSession] {
        let json = EvaluationUI.makeISO8601JSONDecoder()
        if let list = try? json.decode([EvaluationSession].self, from: data) { return list }
        if let one = try? json.decode(EvaluationSession.self, from: data) { return [one] }
        let plist = PropertyListDecoder()
        if let list = try? plist.decode([EvaluationSession].self, from: data) { return list }
        return [try plist.decode(EvaluationSession.self, from: data)]
    }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        EvaluationUI.runImport(title: "Importing", urls: urls, from: self, decode: { data in
            let decoded = try Self.decodeSessions(from: data)
            for session in decoded { _ = try EvaluationSessionManager.shared.save(session) }
            return decoded
        }) { [weak self] _, failures in
            guard let self else { return }
            loadData(animated: true)
            if let first = failures.first {
                EvaluationUI.presentOKAlert(title: "Import Failed", message: .init(first.localizedDescription), from: self)
            } else {
                Indicator.present(title: "Completed", preset: .done, referencingView: view)
            }
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) { tableView.deselectRow(at: indexPath, animated: true) }

    func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
            guard let self else {
                done(false)
                return
            }
            do {
                try EvaluationSessionManager.shared.delete(id: id)
                sessions.removeAll { $0.id == id }
                applySnapshot(animated: true)
                done(true)
            } catch { done(false) }
        }.with { $0.image = UIImage(systemName: "trash") }
        return UISwipeActionsConfiguration(actions: [delete])
    }
}

private final class HistoryCell: UITableViewCell {
    private var session: EvaluationSession?
    private lazy var pageView = ConfigurablePageView { [weak self] in self?.session.map { EvaluationStatusController(session: $0) } }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        clipsToBounds = true
        let wrapper = AutoLayoutMarginView(pageView)
        contentView.addSubview(wrapper)
        wrapper.snp.makeConstraints { $0.edges.equalToSuperview() }
        pageView.descriptionLabel.numberOfLines = 1
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        session = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        preservesSuperviewLayoutMargins = false
        separatorInset = .zero
        layoutMargins = .zero
    }

    func load(session: EvaluationSession, modelTitle: String) {
        self.session = session
        pageView.configure(icon: .init(systemName: "chart.bar.xaxis"))
        pageView.configure(title: modelTitle)
        let cases = session.allCases
        let succeeded = cases.count { $0.results.last?.outcome == .pass }
        let failed = cases.count { $0.results.last?.outcome == .fail }
        pageView.configure(description: String(localized: "\(succeeded) succeeded, \(failed) failed, \(cases.count) tests"))
    }
}
