import Combine
import SnapKit
import Storage
import UIKit

/// One line of small secondary text with a thin progress bar beneath, at the bottom of the sidebar between the
/// settings and search buttons (like the Files app's "Syncing 448 items to iCloud"). Hidden when idle.
final class SidebarSyncStatusView: UIView {
    let label = UILabel().with {
        $0.font = .preferredFont(forTextStyle: .caption1)
        $0.adjustsFontForContentSizeCategory = false
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.numberOfLines = 1
        $0.lineBreakMode = .byTruncatingTail
        $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        $0.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    let progressView = UIProgressView(progressViewStyle: .bar).with {
        $0.progressTintColor = .accent
        $0.trackTintColor = .tertiarySystemFill
        $0.layer.cornerRadius = 1
        $0.clipsToBounds = true
    }

    private(set) var display: SidebarSyncStatusDisplay?
    /// Called when the row is tapped with the action of the state currently shown.
    var onTap: ((SidebarSyncStatusDisplay.TapAction) -> Void)?

    private var baseline = SidebarSyncTransferBaseline()
    private var cancellables: Set<AnyCancellable> = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isAccessibilityElement = true
        accessibilityTraits = .button

        let stack = UIStackView(arrangedSubviews: [label, progressView]).with {
            $0.axis = .vertical
            $0.alignment = .fill
            $0.spacing = 4
        }
        addSubview(stack)
        stack.snp.makeConstraints { make in
            make.left.right.equalToSuperview()
            make.centerY.equalToSuperview()
            make.top.greaterThanOrEqualToSuperview()
            make.bottom.lessThanOrEqualToSuperview()
        }
        progressView.snp.makeConstraints { make in
            make.height.equalTo(2)
        }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    /// Subscribes to migration progress and the iCloud sync monitor (existing publishers only; no polling).
    func bindToLiveSources() {
        cancellables.removeAll()
        #if DEBUG
            if let preview = SidebarSyncStatusPreview.current {
                apply(SidebarSyncStatusModel.display(for: preview.input))
                return
            }
        #endif
        let monitor = DataAreaSyncStatusMonitor.shared
        Publishers.CombineLatest3(
            DataAreaMigrationCoordinator.shared.progress,
            monitor.status,
            monitor.transfer,
        )
        .ensureMainThread()
        .sink { [weak self] progress, status, transfer in
            self?.update(migration: progress, status: status, transfer: transfer)
        }
        .store(in: &cancellables)
    }

    func update(migration: MigrationProgress, status: DataAreaSyncStatus, transfer: DataAreaSyncTransfer) {
        let total = baseline.record(pending: transfer.pendingCount)
        let input = SidebarSyncStatusInput(
            migration: migration,
            uploadingConversations: transfer.uploadingConversations,
            downloadingConversations: transfer.downloadingConversations,
            transferTotal: total,
            issue: SidebarSyncStatusInput.issue(for: status),
        )
        apply(SidebarSyncStatusModel.display(for: input))
    }

    func apply(_ display: SidebarSyncStatusDisplay?) {
        guard display != self.display else { return }
        self.display = display
        guard let display else {
            isHidden = true
            label.text = nil
            accessibilityLabel = nil
            return
        }
        isHidden = false
        label.text = display.text
        label.textColor = display.isWarning ? .systemOrange : .secondaryLabel
        accessibilityLabel = display.text
        if let progress = display.progress {
            progressView.isHidden = false
            progressView.setProgress(Float(progress), animated: false)
        } else {
            progressView.isHidden = true
        }
    }

    @objc func handleTap() {
        guard let display else { return }
        onTap?(display.tapAction)
    }
}

#if DEBUG
    /// Debug-only fixed states for simulator screenshots: launch with `FLOWDOWN_SIDEBAR_SYNC_PREVIEW=<case>`.
    enum SidebarSyncStatusPreview: String {
        static let environmentKey = "FLOWDOWN_SIDEBAR_SYNC_PREVIEW"

        case idle
        case migration
        case uploading
        case downloading
        case syncing
        case storageFull = "storage-full"
        case notSignedIn = "not-signed-in"

        static var current: SidebarSyncStatusPreview? {
            guard let raw = ProcessInfo.processInfo.environment[environmentKey] else { return nil }
            return SidebarSyncStatusPreview(rawValue: raw)
        }

        var input: SidebarSyncStatusInput {
            switch self {
            case .idle:
                SidebarSyncStatusInput()
            case .migration:
                SidebarSyncStatusInput(migration: MigrationProgress(phase: .conversations, completed: 137, total: 369))
            case .uploading:
                SidebarSyncStatusInput(uploadingConversations: 3)
            case .downloading:
                SidebarSyncStatusInput(downloadingConversations: 12, transferTotal: 40)
            case .syncing:
                SidebarSyncStatusInput(uploadingConversations: 3, downloadingConversations: 12, transferTotal: 30)
            case .storageFull:
                SidebarSyncStatusInput(uploadingConversations: 3, issue: .storageFull)
            case .notSignedIn:
                SidebarSyncStatusInput(issue: .notSignedIn)
            }
        }
    }
#endif
