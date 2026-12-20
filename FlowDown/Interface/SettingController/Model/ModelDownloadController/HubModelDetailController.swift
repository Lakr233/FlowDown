import ConfigurableKit
import MarkdownParser
import MarkdownView
import UIEffectKit
import UIKit

class HubModelDetailController: SettingPageController {
    let model: HubModelDownloadController.RemoteModel
    let card = ModelCardView()
    let markdownContainerView = UIView()
    let indicator = UIActivityIndicatorView(style: .medium)
    let downloadButtonIndicator = UIActivityIndicatorView(style: .medium)
    var task: Task<Void, Error>?

    private var requiresUpdateHeight = false
    private var requiresMatchingWidth: CGFloat = 0
    var downloadSize: UInt64? { didSet { updateBarItems() } }

    init(model: HubModelDownloadController.RemoteModel) {
        self.model = model
        super.init(title: "Model Detail")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        markdownContainerView.clipsToBounds = true
        let url = URL(string: "https://huggingface.co/")!.appendingPathComponent(model.id).appendingPathComponent("resolve/main/README.md")
        task = Task.detached { [weak self] in
            let data = try await URLSession.shared.data(from: url).0
            guard let markdown = String(data: data, encoding: .utf8) else { return }
            let sanitized = markdown.replacingOccurrences(of: #"(?m)(?s)^(?:---)(.*?)(?:---|\.\.\.)"#, with: "", options: .regularExpression)
            await MainActor.run { [weak self] in self?.setMarkdownContent(sanitized) }
        }
    }

    @MainActor
    func setMarkdownContent(_ markdown: String) {
        var theme = MarkdownTheme()
        theme.align(to: UIFont.preferredFont(forTextStyle: .subheadline).pointSize)
        let package = MarkdownContent(repairing: MarkdownParser().parse(markdown), theme: theme)
        let markdownView = MarkdownTextView().with {
            $0.theme = theme
            $0.trackedScrollView = scrollView
            $0.setContentImmediately(package)
            $0.alpha = 0
            $0.linkHandler = { [weak self] link, _, _ in
                guard let self else { return }
                MarkdownLinkTapHandler.handle(link, from: view, dismissingOnOpen: self)
            }
        }
        markdownContainerView.addSubview(markdownView)
        markdownView.snp.makeConstraints { $0.edges.equalToSuperview() }
        view.doWithAnimation { [self] in
            requiresUpdateHeight = true
            view.setNeedsLayout()
            view.layoutIfNeeded()
        } completion: { [self] in
            indicator.stopAnimating()
            UIView.animate(withDuration: 0.3) { markdownView.alpha = 1 }
            markdownView.setNeedsLayout()
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        guard let markdownView = markdownContainerView.subviews.first as? MarkdownTextView else { return }
        let width = markdownContainerView.bounds.width
        guard requiresUpdateHeight || width != requiresMatchingWidth else { return }
        markdownView.snp.remakeConstraints { make in
            make.edges.equalToSuperview()
            make.height.equalTo(markdownView.boundingSize(for: width).height).priority(.required)
        }
        requiresUpdateHeight = false
        requiresMatchingWidth = width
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
        addActionRow(icon: "safari", title: "Open in Hugging Face", description: "\(modelID)") { _ in
            if let url = URL(string: "https://huggingface.co/\(modelID)") { UIApplication.shared.open(url) }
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
            let item = UIBarButtonItem.duoItem(
                title: String(localized: "Done"),
                symbol: "checkmark",
                priority: .high,
            )
            item.style = .done
            item.target = self
            item.action = #selector(download)
            navigationItem.rightBarButtonItem = item
        } else if let downloadSize {
            let title = downloadSize > 0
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
            navigationItem.rightBarButtonItem = nil
            downloadButtonIndicator.startAnimating()
            let spinnerItem = UIBarButtonItem(customView: downloadButtonIndicator)
            spinnerItem.title = String(localized: "Download")
            spinnerItem.accessibilityLabel = String(localized: "Download")
            spinnerItem.applyDuoPriority(.standard)
            navigationItem.rightBarButtonItem = spinnerItem
            Task.detached { [weak self] in await self?.checkDownloadSize() }
        }
    }

    func checkDownloadSize() async {
        do {
            let size = try await ModelManager.shared.checkModelSizeFromHugginFace(identifier: model.id)
            await MainActor.run { downloadSize = size }
        } catch {
            Logger.model.errorFile("failed to check model size: \(error)")
            await MainActor.run { downloadSize = 0 }
        }
    }

    @objc func download() {
        if ModelManager.shared.localModelExists(repoIdentifier: model.id) {
            navigationController?.popViewController()
            return
        }
        let downloadController = HubModelDownloadProgressController(model: model)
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
