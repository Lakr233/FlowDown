import UIKit

class HubModelDownloadProgressController: UIViewController {
    let model: HubModelSummary
    let downloader: HubModelDownloader
    private var snapshot = HubDownloadSnapshot()
    private var modelIsDownloaded = false
    private var task: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    var onDismiss: () -> Void = {}

    private let contentStackView = makeStack(.vertical, spacing: 32, alignment: .center)
    private let bottomStackView = makeStack(.vertical, spacing: 32, alignment: .center)
    private let progressContentStackView = makeStack(.vertical, spacing: 16)
    private let statusImageView = UIImageView().with { $0.contentMode = .scaleAspectFit }
    private let progressBar = HubDownloadProgressBar()
    private let percentageLabel = makeLabel()
    private let speedLabel = makeLabel(alignment: .right)
    private let bytesLabel = makeLabel(color: .secondaryLabel)
    private let currentFileLabel = makeLabel(lines: 0)
    private let errorMessageLabel = makeLabel(color: .systemRed, lines: 0, alignment: .center)
    private let modelIdLabel = makeLabel(font: .monospacedSystemFont(ofSize: 13, weight: .regular), color: .secondaryLabel, lines: 0, alignment: .center)
    private let oversizeWarningLabel = makeLabel(color: .systemRed, lines: 0, alignment: .center).with {
        $0.alpha = 0
        $0.attributedText = NSAttributedString(
            string: String(localized: "This model is likely too large to fit in the available memory."),
            attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue],
        )
    }

    private let cancelButton = UIButton(type: .system).with { $0.setTitle(String(localized: "Cancel"), for: .normal) }
    private let closeButton = UIButton(type: .system).with { $0.setTitle(String(localized: "Close"), for: .normal) }

    init(model: HubModelSummary, transport: HubTransport = URLSessionHubTransport.shared) {
        self.model = model
        downloader = ModelManager.shared.makeHubDownloader(source: model.source, repository: model.id, transport: transport)
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Downloading Model")
        modalTransitionStyle = .coverVertical
        modalPresentationStyle = .formSheet
        isModalInPresentation = true
        preferredContentSize = CGSize(width: 500, height: 500)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
        setupUI()
        downloader.onUpdate = { [weak self] snapshot in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(snapshot) } }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard task == nil else { return }
        ConversationSessionManager.shared.modelDownloadDidStart()
        // Ask for extra time when the app moves to the background; anything not finished by
        // then stays staged and resumes on the next attempt.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ModelDownload") { [weak self] in self?.endBackgroundTask() }
        let downloader = downloader
        task = Task.detached { [weak self] in
            var downloadError: Error?
            do { try await ModelManager.shared.downloadHubModel(with: downloader) } catch { downloadError = error }
            // Also when this page is gone: the download runs on without it.
            await ConversationSessionManager.shared.modelDownloadDidEnd()
            await self?.finish(error: downloadError)
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed else { return }
        onDismiss()
        onDismiss = {}
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        endBackgroundTask()
    }

    private func setupUI() {
        progressBar.snp.makeConstraints { $0.height.equalTo(4) }
        statusImageView.snp.makeConstraints { $0.width.height.equalTo(48) }

        let headerStack = Self.makeStack(.horizontal, distribution: .equalSpacing)
        [percentageLabel, speedLabel].forEach(headerStack.addArrangedSubview)
        let keepRunning = Self.makeLabel(text: String(localized: "Download in progress, please keep app running in foreground."), lines: 0)
        [headerStack, progressBar, bytesLabel, currentFileLabel, keepRunning].forEach(progressContentStackView.addArrangedSubview)
        [cancelButton, modelIdLabel].forEach(bottomStackView.addArrangedSubview)

        view.addSubviews([contentStackView, bottomStackView, oversizeWarningLabel])
        contentStackView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.leading.trailing.equalToSuperview().inset(32)
        }
        bottomStackView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(32)
            make.bottom.equalTo(view.safeAreaLayoutGuide).offset(-32)
        }
        oversizeWarningLabel.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(32)
            make.bottom.equalTo(bottomStackView.snp.top).offset(-16)
        }

        modelIdLabel.text = model.id
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        updateContent()
    }

    @objc private func cancelTapped() {
        // Cancelling the task makes the downloader delete its staged files.
        task?.cancel()
        dismiss(animated: true)
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    private func updateContent() {
        contentStackView.arrangedSubviews.forEach {
            contentStackView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 48, weight: .regular)
        let finished = snapshot.error != nil || modelIsDownloaded
        if let errorText = snapshot.error?.localizedDescription {
            statusImageView.image = UIImage(systemName: modelIsDownloaded ? "checkmark.circle.badge.xmark" : "xmark.circle.fill", withConfiguration: symbolConfig)
            statusImageView.tintColor = .systemRed
            contentStackView.addArrangedSubview(statusImageView)
            if modelIsDownloaded {
                let titles = Self.makeStack(.vertical, spacing: 8, alignment: .center)
                [
                    Self.makeLabel(text: String(localized: "Model is downloaded, but there seems to be a problem loading it."), font: .boldSystemFont(ofSize: 17), color: .systemRed, lines: 0, alignment: .center),
                    Self.makeLabel(text: String(localized: "Either model is corrupted or not supported."), font: .boldSystemFont(ofSize: 17), color: .systemRed, lines: 0, alignment: .center),
                ].forEach(titles.addArrangedSubview)
                contentStackView.addArrangedSubview(titles)
            }
            errorMessageLabel.text = errorText
            errorMessageLabel.font = .systemFont(ofSize: modelIsDownloaded ? 13 : 17)
            [errorMessageLabel, closeButton].forEach(contentStackView.addArrangedSubview)
        } else if modelIsDownloaded {
            statusImageView.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: symbolConfig)
            statusImageView.tintColor = .systemGreen
            let completeTitle = Self.makeLabel(text: String(localized: "Model Download Complete"), font: .boldSystemFont(ofSize: 17), lines: 0, alignment: .center)
            [statusImageView, completeTitle, closeButton].forEach(contentStackView.addArrangedSubview)
        } else {
            contentStackView.addArrangedSubview(progressContentStackView)
            progressContentStackView.snp.remakeConstraints { $0.width.equalTo(contentStackView) }
            cancelButton.isEnabled = isCancellable
            cancelButton.alpha = isCancellable ? 1 : 0
        }
        cancelButton.isHidden = finished
        updateOversizeWarning()
    }

    private var isCancellable: Bool { snapshot.phase == .preparing || snapshot.phase == .downloading || snapshot.phase == .verifying }

    private func apply(_ value: HubDownloadSnapshot) {
        guard !modelIsDownloaded, snapshot.error == nil else { return }
        snapshot = value
        updateProgress()
    }

    private func updateProgress() {
        let fraction = snapshot.totalBytes > 0 ? snapshot.fractionCompleted : nil
        progressBar.fraction = fraction
        percentageLabel.text = fraction.map { "\(Int($0 * 100))% " + String(localized: "Finished") }
        speedLabel.text = snapshot.bytesPerSecond > 0 ? ByteCountFormatter.string(fromByteCount: snapshot.bytesPerSecond, countStyle: .file) + "/s" : ""
        bytesLabel.text = snapshot.totalBytes > 0
            ? String(localized: "\(HubDownloadError.bytes(snapshot.completedBytes)) of \(HubDownloadError.bytes(snapshot.totalBytes))")
            : nil
        switch snapshot.phase {
        case .preparing: currentFileLabel.text = String(localized: "Sending Hello...")
        case .installing: currentFileLabel.text = String(localized: "Installing Model...")
        case .verifying: currentFileLabel.text = String(format: String(localized: "Verifying %@..."), snapshot.currentFile)
        default: currentFileLabel.text = snapshot.currentFile.isEmpty ? nil : String(format: String(localized: "Process %@..."), snapshot.currentFile)
        }
        cancelButton.isEnabled = isCancellable
        UIView.animate(withDuration: 0.2) {
            self.view.layoutIfNeeded()
            self.cancelButton.alpha = self.isCancellable ? 1 : 0
        }
        updateOversizeWarning()
    }

    private func updateOversizeWarning() {
        let isOversize = Double(snapshot.totalBytes) > Double(ProcessInfo.processInfo.physicalMemory) * 0.8
        UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.7, initialSpringVelocity: 0.5, options: [.curveEaseInOut]) {
            self.oversizeWarningLabel.alpha = isOversize ? 1 : 0
        }
    }

    @MainActor
    private func finish(error: Error?) {
        endBackgroundTask()
        if let error {
            if (error as? HubDownloadError) == .cancelled { return }
            snapshot.error = (error as? HubDownloadError) ?? HubModelDownloader.map(error, cancelled: false)
        } else {
            snapshot = downloader.snapshot
            modelIsDownloaded = true
        }
        UIView.animate(withDuration: 0.3) { self.updateContent() }
    }

    private static func makeStack(_ axis: NSLayoutConstraint.Axis, spacing: CGFloat = 0, alignment: UIStackView.Alignment = .fill, distribution: UIStackView.Distribution = .fill) -> UIStackView {
        UIStackView().with {
            $0.axis = axis
            $0.spacing = spacing
            $0.alignment = alignment
            $0.distribution = distribution
        }
    }

    private static func makeLabel(text: String? = nil, font: UIFont = .systemFont(ofSize: 17), color: UIColor? = nil, lines: Int = 1, alignment: NSTextAlignment = .natural) -> UILabel {
        UILabel().with {
            $0.text = text
            $0.font = font
            if let color { $0.textColor = color }
            $0.numberOfLines = lines
            $0.textAlignment = alignment
        }
    }
}

/// The bar of a download. While its size is not known, a light runs along the bar instead of a share being filled.
final class HubDownloadProgressBar: UIView {
    /// The share that is done, nil while the size is not known.
    var fraction: Double? {
        didSet {
            guard fraction != oldValue else { return }
            // The light has the whole bar to run in; the share grows from the start.
            if oldValue == nil { fill.frame = directionalFrame(CGRect(x: 0, y: 0, width: 0, height: bounds.height)) }
            update()
        }
    }

    private let fill = UIView().with { $0.backgroundColor = .tintColor }
    private let light = ShimmerLayer().with { $0.colors = [UIColor.clear, .white, .clear].map(\.cgColor) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemGray
        layer.cornerRadius = 2
        clipsToBounds = true
        addSubview(fill)
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently
        accessibilityLabel = String(localized: "Downloading Model")
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        update()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        update()
    }

    @objc private func update() {
        light.stop()
        if fraction == nil, window != nil, !UIAccessibility.isReduceMotionEnabled { light.start() }
        fill.layer.mask = fraction == nil ? light : nil
        accessibilityValue = fraction?.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)) ?? String(localized: "Loading...")
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = directionalFrame(CGRect(x: 0, y: 0, width: bounds.width * (fraction ?? 1), height: bounds.height))
        light.fit(width: fill.bounds.width, in: fill.bounds, rightToLeft: laysOutRightToLeft)
    }
}
