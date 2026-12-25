// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Layout ported from Irisin's WelcomeRepositoriesController through Apelin's WelcomeListPage.

import ChatClientKit
import Combine
import SnapKit
import Storage
import UIKit

final class WelcomeModelPage: UIViewController, UITableViewDelegate {
    nonisolated enum Section: Hashable { case notice, appleIntelligence, other }
    nonisolated enum Row: Hashable { case appleIntelligence, privateCloudCompute, cloudModel, localModel }

    private let flow: WelcomeFlow
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private var cancellables: Set<AnyCancellable> = []

    private lazy var dataSource = UITableViewDiffableDataSource<Section, Row>(tableView: tableView) { [unowned self] tv, indexPath, row in
        let cell = tv.dequeueReusableCell(withIdentifier: "model", for: indexPath)
        configure(cell, for: row)
        return cell
    }
    private lazy var appleIntelligenceSwitch = makeSwitch { ModelManager.shared.appleIntelligenceEnabled = $0 }
    private lazy var privateCloudComputeSwitch = makeSwitch { ModelManager.shared.privateCloudComputeEnabled = $0 }

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Choose a Model")
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(flow:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = WelcomeFlow.groupedBackground
        tableView.with {
            $0.backgroundColor = WelcomeFlow.groupedBackground
            $0.delegate = self
            $0.register(UITableViewCell.self, forCellReuseIdentifier: "model")
            $0.dataSource = dataSource
        }
        let actionBar = WelcomeActionBar(title: String(localized: "Next")) {}
        actionBar.update(title: String(localized: "Next")) { [weak self, weak actionBar] in self?.flow.showSync(from: actionBar) }
        [tableView, actionBar].forEach(view.addSubview)
        tableView.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.equalTo(actionBar.snp.top)
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }

        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        snapshot.appendSections([.notice])
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            snapshot.appendSections([.appleIntelligence])
            snapshot.appendItems([.appleIntelligence, .privateCloudCompute], toSection: .appleIntelligence)
        }
        snapshot.appendSections([.other])
        snapshot.appendItems([.cloudModel, .localModel], toSection: .other)
        dataSource.apply(snapshot, animatingDifferences: false)

        ModelManager.shared.modelChangedPublisher
            .ensureMainThread()
            .sink { [weak self] _ in self?.reconfigureRows() }
            .store(in: &cancellables)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        reconfigureRows()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Only after returning so a cancelled swipe back preserves the editor's model.
        WelcomeExperience.discardBlankPendingCloudModel()
    }

    static func footerReason(local: String?, privateCloudCompute: String?) -> String? {
        [local, privateCloudCompute].compactMap(\.self).first { !$0.isEmpty }
    }

    private func configure(_ cell: UITableViewCell, for row: Row) {
        var content = cell.defaultContentConfiguration()
        content.textProperties.color = .label
        cell.tintColor = .accent
        cell.selectionStyle = .default
        cell.accessoryView = nil
        cell.accessoryType = .none

        switch row {
        case .appleIntelligence, .privateCloudCompute:
            let isLocal = row == .appleIntelligence
            let toggle = isLocal ? appleIntelligenceSwitch : privateCloudComputeSwitch
            let available = isLocal ? PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable : PrivateCloudComputeCenter.shared.isAvailable
            let isOn = isLocal ? ModelManager.shared.appleIntelligenceEnabled : ModelManager.shared.privateCloudComputeEnabled
            content.text = isLocal ? AppleIntelligenceModelNames.local : AppleIntelligenceModelNames.privateCloudCompute
            toggle.isEnabled = available
            toggle.setOn(available && isOn, animated: false)
            cell.accessoryView = toggle
            cell.selectionStyle = .none
        case .cloudModel:
            content.text = String(localized: "Connect a Cloud Service")
            cell.accessoryType = ModelManager.shared.cloudModels.value.contains { !$0.model_identifier.isEmpty } ? .checkmark : .disclosureIndicator
        case .localModel:
            content.text = String(localized: "Download a Local Model")
            cell.accessoryType = !ModelManager.shared.localModels.value.isEmpty ? .checkmark : .disclosureIndicator
        }
        cell.contentConfiguration = content
    }

    private func makeSwitch(_ onChange: @escaping (Bool) -> Void) -> UISwitch {
        UISwitch().with { view in
            view.onTintColor = .accent
            view.addAction(UIAction { [weak view] _ in
                guard let view else { return }
                onChange(view.isOn)
                ModelManager.shared.checkDefaultModels()
            }, for: .valueChanged)
        }
    }

    private func reconfigureRows() {
        guard isViewLoaded else { return }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func headerFooter(_ configuration: UIListContentConfiguration, text: String) -> UIView {
        var config = configuration
        config.text = text
        return UITableViewHeaderFooterView().with { $0.contentConfiguration = config }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let target: UIViewController
        switch dataSource.itemIdentifier(for: indexPath) {
        case .localModel:
            target = HubModelDownloadController()
        case .cloudModel:
            WelcomeExperience.discardBlankPendingCloudModel()
            let model = ModelManager.shared.newCloudModel(profile: CloudModel(deviceId: Storage.deviceId))
            WelcomeExperience.setPendingCloudModel(model.id)
            target = CloudModelEditorController(identifier: model.id)
        case .appleIntelligence, .privateCloudCompute, nil:
            return
        }
        target.navigationItem.largeTitleDisplayMode = .never
        navigationController?.pushViewController(target, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func tableView(_: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        switch dataSource.sectionIdentifier(for: section) {
        case .notice:
            var config = UIListContentConfiguration.groupedHeader()
            config.textProperties.font = .preferredFont(forTextStyle: .body)
            config.textProperties.color = .secondaryLabel
            config.textProperties.transform = .none
            return headerFooter(config, text: String(localized: "Pick a model to start chatting, or add one later in Settings."))
        case .appleIntelligence: return headerFooter(.groupedHeader(), text: String(localized: "Apple Intelligence"))
        case .other: return headerFooter(.groupedHeader(), text: String(localized: "Other Models"))
        case nil: return nil
        }
    }

    func tableView(_: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        dataSource.sectionIdentifier(for: section) == .notice ? .leastNormalMagnitude : UITableView.automaticDimension
    }

    func tableView(_: UITableView, viewForFooterInSection section: Int) -> UIView? {
        let localReason: String? = {
            guard #available(iOS 26.0, macCatalyst 26.0, *), !PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable else { return nil }
            return AppleIntelligenceModel.shared.availabilityDescription.map { String(localized: $0) }
        }()
        guard dataSource.sectionIdentifier(for: section) == .appleIntelligence,
              let reason = Self.footerReason(local: localReason, privateCloudCompute: PrivateCloudComputeCenter.shared.unavailableText)
        else { return nil }
        var config = UIListContentConfiguration.groupedFooter()
        config.textProperties.font = .preferredFont(forTextStyle: .footnote)
        config.textProperties.color = .secondaryLabel
        return headerFooter(config, text: reason)
    }
}
