import SnapKit
import UIKit

/// A page that shows how far something is: a title, rows (`MigrationStepCell`), and the buttons below them.
class StepsPage: UIViewController {
    let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let headerContainer = UIView()
    let titleLabel = UILabel().with {
        $0.font = WelcomeFlow.titleFont
        $0.textColor = .label
        $0.textAlignment = .center
        $0.numberOfLines = 0
        $0.adjustsFontSizeToFitWidth = true
        $0.minimumScaleFactor = 0.75
        $0.accessibilityTraits = .header
    }
    let subtitleLabel = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.numberOfLines = 0
    }
    private(set) lazy var actionBar = WelcomeActionBar(
        title: String(localized: "Updating…"),
        isPrimaryEnabled: false,
        action: {},
    )

    init() {
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.hidesBackButton = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        // A sheet is a level up, where black turns to gray.
        traitOverrides.userInterfaceLevel = .base
        view.backgroundColor = .systemGroupedBackground
        buildHeaderView()

        tableView.with {
            $0.backgroundColor = .systemGroupedBackground
            $0.register(MigrationStepCell.self, forCellReuseIdentifier: "step")
            $0.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: "text")
            $0.tableHeaderView = headerContainer
        }

        [tableView, actionBar].forEach(view.addSubview)
        tableView.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.equalTo(actionBar.snp.top)
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
        // Nothing scrolls below it: it has the color of the page.
        actionBar.blur.isHidden = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        navigationController?.view.tintColor = .accent
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTableHeaderIfNeeded()
    }

    /// Everything but the rows.
    func show(title: String, subtitle: String, actionBar bar: MigrationActionBarState) {
        titleLabel.text = title
        subtitleLabel.text = subtitle
        actionBar.update(
            title: bar.primaryTitle,
            isPrimaryEnabled: bar.isPrimaryEnabled,
            secondaryTitle: bar.secondaryTitle,
            action: { [weak self] in self?.handleAction(bar.primaryAction) },
            secondaryAction: { [weak self] in self?.handleAction(bar.secondaryAction) },
        )
        layoutTableHeaderIfNeeded()
    }

    func handleAction(_: MigrationBarAction) {}

    private func buildHeaderView() {
        let stack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel]).with {
            $0.axis = .vertical
            $0.alignment = .fill
            $0.spacing = 12
        }
        headerContainer.addSubview(stack)
        stack.snp.makeConstraints { make in
            make.top.equalToSuperview().inset(18)
            make.leading.trailing.equalToSuperview().inset(28)
            make.bottom.equalToSuperview().inset(14)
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

    /// Above or below the rows of a section.
    func makeText(_ text: String, style: UIListContentConfiguration, font: UIFont.TextStyle, bottom: CGFloat? = nil) -> UIView? {
        var content = style
        content.text = text
        content.textProperties.font = .preferredFont(forTextStyle: font)
        content.textProperties.color = .secondaryLabel
        content.textProperties.transform = .none
        content.directionalLayoutMargins.leading = MigrationStepCell.inset
        content.directionalLayoutMargins.trailing = MigrationStepCell.inset
        if let bottom { content.directionalLayoutMargins.bottom = bottom }
        content.axesPreservingSuperviewLayoutMargins = []
        let view = tableView.dequeueReusableHeaderFooterView(withIdentifier: "text")
        view?.contentConfiguration = content
        return view
    }
}
