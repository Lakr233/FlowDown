import AlertController
import ConfigurableKit
import Storage
import UIKit
import UniformTypeIdentifiers

class EvaluationAssistantController: StackScrollController, UIDocumentPickerDelegate, UIDropInteractionDelegate {
    private static let manifestDropTypeIdentifiers: [String] = [
        UTType(filenameExtension: "fdem")?.identifier ?? "wiki.qaq.fdem",
        UTType.json.identifier,
        UTType.fileURL.identifier,
    ]

    let identifier: ModelManager.ModelIdentifier
    var options: EvaluationOptions

    init(identifier: ModelManager.ModelIdentifier) {
        self.identifier = identifier
        options = EvaluationOptions(modelIdentifier: identifier, manifesets: EvaluationManifest.all)
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Evaluation Assistant")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addInteraction(UIDropInteraction(delegate: self))
        let moreBarItem = MenuHost.barButtonItem(
            title: String(localized: "More"),
            symbol: "ellipsis",
            accessibilityLabel: String(localized: "More"),
            priority: .low,
        ) { [weak self] in
            [
                UIMenu(options: [.displayInline], children: [
                    UIAction(title: String(localized: "Import Test Manifest"), image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                        guard let self else { return }
                        EvaluationUI.presentDocumentPicker(utTypeIdentifier: "wiki.qaq.fdem", delegate: self, from: self)
                    },
                ]),
                UIMenu(options: [.displayInline], children: [
                    UIAction(title: String(localized: "Evaluation History"), image: UIImage(systemName: "clock.arrow.circlepath")) { [weak self] _ in
                        self?.navigationController?.pushViewController(EvaluationHistoryController())
                    },
                ]),
            ]
        }
        navigationItem.rightBarButtonItems = [
            EvaluationUI.barButton(symbol: "play.fill", title: String(localized: "Start"), style: .done, priority: .high, target: self, action: #selector(startTapped)),
            moreBarItem,
        ]
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshEx()
    }

    override func setupContentViews() {
        super.setupContentViews()
        EvaluationUI.addHeader(String(localized: "Model"), to: stackView)
        EvaluationUI.addRow(ConfigurableInfoView().with {
            $0.configure(icon: .init(systemName: "cpu"))
            $0.configure(title: String(localized: "Evaluation Model"))
            $0.configure(description: String(localized: "The model used for evaluation."))
            $0.configure(value: EvaluationUI.modelTitle(for: identifier))
        }, to: stackView)
        EvaluationUI.addFooter(String(localized: "Configuration will be locked after evaluation starts. Make sure the model selection is correct. To adjust temperature and other parameters, set them in the model's Extra Body. Configuration differences directly affect report accuracy."), to: stackView)

        EvaluationUI.addHeader(String(localized: "Run Settings"), to: stackView)
        addPickerRow(
            icon: "arrow.triangle.2.circlepath", title: "Concurrency Limit",
            description: "Sets the maximum number of concurrent network requests. Higher is faster, but too many requests may exhaust resources or trigger API rate limits.",
            values: [1, 4, 8, 16, 32, 64],
            current: { self.options.options.maxConcurrentRequests }, set: { self.options.options.maxConcurrentRequests = $0 },
            label: { String(localized: "\($0) Requests") },
        )
        addPickerRow(
            icon: "repeat", title: "Max Attempts",
            description: "Maximum executions allowed per test case (including retries). Stop after the first success.",
            values: Array(1 ... 8),
            current: { self.options.options.shots }, set: { self.options.options.shots = $0 },
            label: { String(localized: "\($0) attempts") },
        )

        guard !options.manifesets.isEmpty else {
            EvaluationUI.addFooter(String(localized: "No manifest selected."), to: stackView)
            return
        }
        for manifest in options.manifesets {
            EvaluationUI.addHeader(String(localized: manifest.title), to: stackView)
            for suite in manifest.suites {
                EvaluationUI.addRow(ConfigurableToggleActionView().with {
                    $0.boolValue = !options.excludedSuites.contains(suite.id)
                    $0.actionBlock = { [weak self] enabled in
                        guard let self else { return }
                        if enabled { options.excludedSuites.removeAll { $0 == suite.id } }
                        else if !options.excludedSuites.contains(suite.id) { options.excludedSuites.append(suite.id) }
                        scheduleRefresh(delay: 2)
                    }
                    $0.configure(icon: .init(systemName: "folder"))
                    $0.configure(title: String("\(String(localized: suite.title)) \(suite.cases.count)"))
                    $0.configure(description: suite.description)
                }, to: stackView)
            }
        }
    }

    @objc private func startTapped() {
        let session = EvaluationSession(options: options)
        do {
            _ = try EvaluationSessionManager.shared.save(session)
            navigationController?.pushViewController(EvaluationStatusController(session: session), animated: true)
        } catch {
            present(AlertViewController(title: "Failed to Start Session", message: .init(error.localizedDescription)) { $0.allowSimpleDispose() }, animated: true)
        }
    }

    /// Decodes a manifest file holding either a list of manifests or a single one,
    /// and throws the single-manifest decoding error when neither shape fits.
    nonisolated static func decodeImportedManifests(from data: Data) throws -> [EvaluationManifest] {
        let decoder = EvaluationUI.makeISO8601JSONDecoder()
        if let list = try? decoder.decode([EvaluationManifest].self, from: data) { return list }
        return [try decoder.decode(EvaluationManifest.self, from: data)]
    }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        EvaluationUI.runImport(title: "Importing Dataset", urls: urls, from: self, decode: Self.decodeImportedManifests(from:)) { [weak self] imported, failures in
            self?.applyImportedManifests(imported, failures: failures)
        }
    }

    private func applyImportedManifests(_ imported: [EvaluationManifest], failures: [Error]) {
        if !imported.isEmpty {
            for item in imported {
                let key = String(localized: item.title)
                options.manifesets.removeAll { String(localized: $0.title) == key }
                options.manifesets.append(item)
            }
            scheduleRefresh(delay: 0)
        }
        if !failures.isEmpty {
            EvaluationUI.presentOKAlert(title: "Import Failed", message: "\(imported.count) manifest(s) imported successfully, \(failures.count) failed.", from: self)
        } else if !imported.isEmpty {
            Indicator.present(title: "Imported \(imported.count) manifest(s).", preset: .done, referencingView: view)
        }
    }

    func dropInteraction(_: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.localDragSession == nil && session.hasItemsConforming(toTypeIdentifiers: Self.manifestDropTypeIdentifiers)
    }

    func dropInteraction(_: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        let payload: MenuDragPayload = (session.localDragSession == nil && session.hasItemsConforming(toTypeIdentifiers: Self.manifestDropTypeIdentifiers))
            ? .evaluationManifestFile
            : .unsupported
        return MenuHost.dropProposal(from: MenuDragDrop.propose(payload: payload, destination: .evaluationAssistant))
    }

    func dropInteraction(_: UIDropInteraction, performDrop session: UIDropSession) {
        guard session.localDragSession == nil else { return }
        let providers = session.items.map(\.itemProvider)
        var collected: [EvaluationManifest] = []
        MenuHost.enqueueDroppedData(
            providers: providers,
            typeIdentifiers: Self.manifestDropTypeIdentifiers,
            label: "evaluation manifest",
            onData: { data in
                collected.append(contentsOf: try Self.decodeImportedManifests(from: data))
            },
            onComplete: { [weak self] _, errors in
                self?.applyImportedManifests(collected, failures: errors)
            },
        )
    }

    private func scheduleRefresh(delay: TimeInterval) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(refreshEx), object: nil)
        perform(#selector(refreshEx), with: nil, afterDelay: delay)
    }

    @objc private func refreshEx() {
        stackView.arrangedSubviews.forEach { $0.removeFromSuperview() }
        setupContentViews()
        for sep in stackView.subviews.compactMap({ $0 as? SeparatorView }) {
            sep.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([sep.heightAnchor.constraint(equalToConstant: 1), sep.widthAnchor.constraint(equalTo: stackView.widthAnchor)])
        }
    }

    private func addPickerRow(
        icon: String, title: String.LocalizationValue, description: String.LocalizationValue,
        values: [Int], current: @escaping () -> Int, set: @escaping (Int) -> Void, label: @escaping (Int) -> String,
    ) {
        let row = ConfigurableInfoView().with {
            $0.configure(icon: .init(systemName: icon))
            $0.configure(title: title)
            $0.configure(description: description)
            $0.configure(value: label(current()))
        }
        row.use { [weak row] in
            let selected = current()
            return values.map { value in
                UIAction(title: label(value), state: selected == value ? .on : .off) { [weak row] _ in
                    set(value)
                    row?.configure(value: label(value))
                }
            }
        }
        EvaluationUI.addRow(row, to: stackView)
    }
}
