import ConfigurableKit
import UIEffectKit
import UIKit

class HubModelDetailController: MarkdownPageController {
    let model: HubModelSummary
    let hub: any ModelHub
    let transport: HubTransport
    let card = ModelCardView()
    let indicator = UIActivityIndicatorView(style: .medium)
    var task: Task<Void, Error>?

    var downloadSize: UInt64? { didSet { updateBarItems() } }
    private var sizeTask: Task<Void, Never>?

    init(model: HubModelSummary, transport: HubTransport = URLSessionHubTransport.shared) {
        self.model = model
        hub = model.source.hub
        self.transport = transport
        super.init(title: "Model Detail")
    }

    deinit {
        task?.cancel()
        sizeTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        markdownContainerView.clipsToBounds = true
        let hub = hub
        let transport = transport
        let repository = model.id
        task = Task { [weak self] in
            let markdown = try? await hub.modelCard(repository: repository, transport: transport)
            guard !Task.isCancelled else { return }
            if let markdown, !markdown.isEmpty {
                self?.fadeIn(markdown)
            } else {
                self?.indicator.stopAnimating()
            }
        }
    }

    @MainActor
    func fadeIn(_ markdown: String) {
        let markdownView = setMarkdownContent(markdown)
        markdownView.alpha = 0
        view.doWithAnimation { [self] in
            view.setNeedsLayout()
            view.layoutIfNeeded()
        } completion: { [self] in
            indicator.stopAnimating()
            UIView.animate(withDuration: 0.3) { markdownView.alpha = 1 }
            markdownView.setNeedsLayout()
        }
    }

    override func setupContentViews() {
        super.setupContentViews()
        view.addSubview(indicator)
        indicator.startAnimating()

        card.icon.image = .modelLocal
        card.label.text = model.id
        addRow(card)
        card.snp.makeConstraints { $0.height.equalTo(128) }
        addRow(markdownContainerView)

        let modelID = model.id
        let webPage = hub.webPageURL(repository: modelID)
        let openTitle: String.LocalizationValue = model.source == .modelScope ? "Open in ModelScope" : "Open in Hugging Face"
        addActionRow(icon: "safari", title: openTitle, description: "\(modelID)") { _ in
            if let webPage { UIApplication.shared.open(webPage) }
        }
        indicator.snp.makeConstraints { $0.center.equalTo(markdownContainerView) }
        markdownContainerView.snp.makeConstraints { $0.height.greaterThanOrEqualTo(200).priority(.high) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateBarItems()
    }

    func updateBarItems() {
        if ModelManager.shared.localModelExists(repoIdentifier: model.id) {
            navigationItem.rightBarButtonItem = .duoDoneItem(target: self, action: #selector(download))
        } else if let downloadSize {
            let staged = ModelManager.shared.stagedHubDownloadBytes(source: model.source, repository: model.id)
            let title = staged != nil
                ? String(localized: "Resume Download")
                : downloadSize > 0
                ? String(localized: "Download (\(ByteCountFormatter.string(fromByteCount: Int64(downloadSize), countStyle: .file)))")
                : String(localized: "Download (Unknown Size)")
            let item = UIBarButtonItem.duoItem(
                title: title,
                accessibilityLabel: title,
                priority: .high,
            )
            item.target = self
            item.action = #selector(download)
            navigationItem.rightBarButtonItem = item
        } else {
            let item = UIBarButtonItem.duoItem(title: String(localized: "Download"), priority: .high)
            item.isEnabled = false
            navigationItem.rightBarButtonItem = item
            guard sizeTask == nil else { return }
            sizeTask = Task { [weak self] in await self?.checkDownloadSize() }
        }
    }

    func checkDownloadSize() async {
        do {
            let files = try await hub.files(repository: model.id, transport: transport)
            downloadSize = UInt64(max(0, files.totalSize))
        } catch {
            if Task.isCancelled { return }
            Logger.model.errorFile("failed to check model size: \(error.logCode)")
            downloadSize = 0
        }
    }

    @objc func download() {
        if ModelManager.shared.localModelExists(repoIdentifier: model.id) {
            navigationController?.popViewController()
            return
        }
        let downloadController = HubModelDownloadProgressController(model: model, transport: transport)
        downloadController.onDismiss = { [weak self] in self?.updateBarItems() }
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(downloadSize ?? 128 * 1024 * 1024 * 1024), countStyle: .file)
        let isVerified = model.id.lowercased().hasPrefix("mlx-community/")
        let title: String.LocalizationValue = isVerified ? "Download Model" : "Unverified Model"
        let message: String.LocalizationValue = isVerified
            ? """
            We are not responsible for the model you are about to download. If we are unable to load this model, the app may crash. Do you want to continue?

            Estimated download size: \(sizeText)
            """
            : """
            Even if you download this model, it may not work or even crash the app. Do you still want to download this model?

            Estimated download size: \(sizeText)
            """
        presentSettingAlert(title: title, message: message, confirmTitle: "Download", cancelTitle: "Cancel", allowSimpleDispose: true, onConfirm: { [weak self] in
            self?.present(downloadController, animated: true)
        })
    }

    class ModelCardView: UIView {
        let shimmerView = ShimmerGridPointsView(frame: .zero).with {
            var cfg = ShimmerGridPointsView.Configuration()
            cfg.spacing = 32.0
            cfg.baseColor = .init(0.99523, 1.0, 0.94)
            cfg.waveSpeed = 2.55
            cfg.waveStrength = 1.48
            cfg.blurRange = 0.04 ... 0.09
            cfg.intensityRange = 0.54 ... 0.78
            cfg.shapeMode = .mixed
            cfg.enableWiggle = false
            cfg.enableEDR = false
            cfg.radiusRange = 3.5 ... 6.5
            $0.configuration = cfg
            $0.alpha = 0.25
        }
        let background = UIView().with { $0.backgroundColor = .accent }
        let icon = UIImageView(image: .modelLocal).with {
            $0.contentMode = .scaleAspectFit
            $0.tintColor = .white
        }
        let label = UILabel().with {
            $0.text = String(localized: "Model Card")
            $0.font = .preferredFont(forTextStyle: .body)
            $0.textColor = .white
            $0.numberOfLines = 0
        }

        init() {
            super.init(frame: .zero)
            clipsToBounds = true
            layer.cornerRadius = 16
            layer.cornerCurve = .continuous
            backgroundColor = .black

            let stack = UIStackView(arrangedSubviews: [icon, label]).with {
                $0.axis = .vertical
                $0.spacing = 16
                $0.alignment = .center
            }
            addSubviews([background, shimmerView, stack])
            background.snp.makeConstraints { $0.edges.equalToSuperview() }
            shimmerView.snp.makeConstraints { $0.edges.equalToSuperview() }
            stack.snp.makeConstraints { make in
                make.left.right.equalToSuperview().inset(16)
                make.center.equalToSuperview()
                make.top.greaterThanOrEqualToSuperview().inset(16)
                make.bottom.lessThanOrEqualToSuperview().inset(16)
            }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }
    }
}
