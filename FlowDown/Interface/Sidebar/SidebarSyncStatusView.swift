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
        // The sidebar of an iPad is narrow, and the number stands at the end.
        $0.adjustsFontSizeToFitWidth = true
        $0.minimumScaleFactor = 0.75
        $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        $0.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    let progressBar = CapsuleProgressBar(color: .accent).with { $0.isHidden = true }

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

        let stack = UIStackView(arrangedSubviews: [label, progressBar]).with {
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
        progressBar.snp.makeConstraints { $0.height.equalTo(4) }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    /// Subscribes to what is erased, migration progress and the iCloud sync monitor (existing publishers only; no polling).
    func bindToLiveSources() {
        cancellables.removeAll()
        #if DEBUG
            if let preview = SidebarSyncStatusPreview.current {
                apply(SidebarSyncStatusModel.display(for: preview.input))
                return
            }
        #endif
        let monitor = DataAreaSyncStatusMonitor.shared
        Publishers.CombineLatest4(
            DataEraser.shared.progress,
            DataAreaMigrationCoordinator.shared.progress,
            monitor.status,
            monitor.transfer,
        )
        .ensureMainThread()
        .sink { [weak self] erase, progress, status, transfer in
            self?.update(erase: erase, migration: progress, status: status, transfer: transfer)
        }
        .store(in: &cancellables)
    }

    func update(erase: DataEraser.Progress? = nil, migration: MigrationProgress, status: DataAreaSyncStatus, transfer: DataAreaSyncTransfer) {
        let total = baseline.record(pending: transfer.pendingCount)
        let input = SidebarSyncStatusInput(
            erase: erase,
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
            progressBar.isHidden = true
            label.text = nil
            accessibilityLabel = nil
            return
        }
        isHidden = false
        label.text = display.text
        label.textColor = display.isWarning ? .systemOrange : .secondaryLabel
        accessibilityLabel = display.text
        // The share before the bar is shown: one that appears has nowhere to slide from.
        progressBar.fraction = display.progress
        progressBar.isHidden = display.progress == nil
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
        case erasing
        case eraseFailed = "erase-failed"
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
            case .erasing:
                SidebarSyncStatusInput(erase: .init(step: .conversations, erased: 137, total: 370))
            case .eraseFailed:
                SidebarSyncStatusInput(erase: .init(step: .failed(left: 3), erased: 367, total: 370))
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
