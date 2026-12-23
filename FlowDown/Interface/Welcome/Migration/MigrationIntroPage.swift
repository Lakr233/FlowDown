import SnapKit
import UIKit

final class MigrationIntroPage: UIViewController, UITableViewDelegate {
    nonisolated enum Section: Hashable { case items }
    nonisolated enum Row: Hashable, CaseIterable {
        case modelsAndServices
        case templatesAndTools
        case conversationsAndAttachments

        var localizedTitle: String {
            switch self {
            case .modelsAndServices:
                String(localized: "Models and Services")
            case .templatesAndTools:
                String(localized: "Templates and Tools")
            case .conversationsAndAttachments:
                String(localized: "Conversations and Attachments")
            }
        }
    }

    private let flow: MigrationFlow
    let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let headerContainer = UIView()
    private(set) lazy var actionBar = WelcomeActionBar(title: String(localized: "Continue")) { [weak self] in
        self?.flow.beginMigrationFromIntro()
    }

    private lazy var dataSource = UITableViewDiffableDataSource<Section, Row>(tableView: tableView) { tv, indexPath, row in
        let cell = tv.dequeueReusableCell(withIdentifier: "intro", for: indexPath)
        var content = cell.defaultContentConfiguration()
        content.text = row.localizedTitle
        content.textProperties.color = .label
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.accessoryType = .none
        cell.accessoryView = nil
        return cell
    }

    init(flow: MigrationFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.hidesBackButton = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(flow:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = WelcomeFlow.groupedBackground
        buildHeaderView()

        tableView.with {
            $0.backgroundColor = WelcomeFlow.groupedBackground
            $0.delegate = self
            $0.register(UITableViewCell.self, forCellReuseIdentifier: "intro")
            $0.dataSource = dataSource
            $0.tableHeaderView = headerContainer
            $0.allowsSelection = false
        }

        [tableView, actionBar].forEach(view.addSubview)
        tableView.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.equalTo(actionBar.snp.top)
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }

        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        snapshot.appendSections([.items])
        snapshot.appendItems(Row.allCases, toSection: .items)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        navigationController?.view.tintColor = .accent
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTableHeaderIfNeeded()
    }

    private func buildHeaderView() {
        let iconShadow = UIView().with {
            $0.layer.shadowColor = UIColor.black.cgColor
            $0.layer.shadowRadius = 4
            $0.layer.shadowOffset = .zero
            $0.layer.shadowOpacity = 0.1
            $0.layer.cornerRadius = 14
            $0.layer.cornerCurve = .continuous
        }
        let iconView = UIImageView(image: .avatar).with {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 14
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        iconShadow.addSubview(iconView)
        iconView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
            make.width.height.equalTo(64)
        }

        let iconWrapper = UIView()
        iconWrapper.addSubview(iconShadow)
        iconShadow.snp.makeConstraints { make in
            make.centerX.top.bottom.equalToSuperview()
        }

        let titleLabel = UILabel().with {
            $0.text = String(localized: "Update FlowDown Data")
            $0.font = WelcomeFlow.titleFont
            $0.textColor = .label
            $0.textAlignment = .center
            $0.numberOfLines = 0
            $0.adjustsFontSizeToFitWidth = true
            $0.minimumScaleFactor = 0.75
            $0.accessibilityTraits = .header
        }

        let subtitleLabel = UILabel().with {
            $0.text = String(localized: "Your models, templates, and conversations will move to the new file format. Your earlier data stays untouched.")
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.numberOfLines = 0
        }

        let stack = UIStackView(arrangedSubviews: [iconWrapper, titleLabel, subtitleLabel]).with {
            $0.axis = .vertical
            $0.alignment = .fill
            $0.spacing = 12
            $0.setCustomSpacing(18, after: iconWrapper)
        }
        headerContainer.addSubview(stack)
        stack.snp.makeConstraints { make in
            make.top.equalToSuperview().inset(12)
            make.leading.trailing.equalToSuperview().inset(28)
            make.bottom.equalToSuperview().inset(12)
        }
    }

    private func layoutTableHeaderIfNeeded() {
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let fitted = headerContainer.systemLayoutSizeFitting(
            target,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        )
        let newFrame = CGRect(x: 0, y: 0, width: width, height: ceil(fitted.height))
        if headerContainer.frame != newFrame {
            headerContainer.frame = newFrame
            tableView.tableHeaderView = headerContainer
        }
    }

    func tableView(_: UITableView, viewForFooterInSection _: Int) -> UIView? {
        var config = UIListContentConfiguration.groupedFooter()
        config.text = String(localized: "Update FlowDown on your other devices too. New content on devices running earlier versions appears here only after they're updated.")
        config.textProperties.font = .preferredFont(forTextStyle: .footnote)
        config.textProperties.color = .secondaryLabel
        return UITableViewHeaderFooterView().with { $0.contentConfiguration = config }
    }
}
