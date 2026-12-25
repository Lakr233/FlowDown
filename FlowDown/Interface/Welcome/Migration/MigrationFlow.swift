import AlertController
import Storage
import UIKit

@MainActor
final class MigrationFlow {
    enum Entry: Equatable {
        case intro
        case progress
        case reimport
        /// Not a migration, but shown the same way.
        case deletion(DeletionKind)
    }

    private static weak var activeFlow: MigrationFlow?

    private weak var navigation: UINavigationController?
    private weak var container: UIViewController?
    private let entry: Entry
    private var finished = false

    #if DEBUG
        private let previewSnapshot: MigrationFlowSnapshot?
        init(entry: Entry, previewSnapshot: MigrationFlowSnapshot? = nil) {
            self.entry = entry
            self.previewSnapshot = previewSnapshot
        }
    #else
        init(entry: Entry) {
            self.entry = entry
        }
    #endif

    /// What the page that is shown was opened for.
    static var presentedEntry: Entry? {
        activeFlow.flatMap { $0.container?.presentingViewController == nil ? nil : $0.entry }
    }

    /// The window is gone, and its page with it: the next one shows it again.
    static func windowClosed(of presenter: UIViewController) {
        if activeFlow?.container?.presentingViewController === presenter { activeFlow = nil }
    }

    @discardableResult
    static func present(from presenter: UIViewController, entry: Entry) -> MigrationFlow? {
        guard activeFlow?.container?.presentingViewController == nil else { return activeFlow }
        guard presenter.viewIfLoaded?.window != nil, presenter.presentedViewController == nil else { return nil }
        // The old data is being deleted, or gone: the page only shows that.
        if entry == .reimport, !OldDataDeletionRun.shared.isOnPage {
            // That something was not moved yet is out of date afterward.
            if OldDataDeletionRun.shared.hasOwnPage { OldDataDeletionRun.shared.forgetResult() }
            DataAreaMigrationCoordinator.shared.openSession()
        }
        let flow = MigrationFlow(entry: entry)
        flow.presentModally(from: presenter, root: flow.makeRootController())
        return flow
    }

    /// While something is deleted nothing else begins: its page is shown instead, and this returns true.
    static func showsRunningDeletion(from presenter: UIViewController) -> Bool {
        if DataEraser.shared.isRunning {
            present(from: presenter, entry: .deletion(.everything))
        } else if OldDataDeletionRun.shared.isRunning {
            present(from: presenter, entry: OldDataDeletionRun.shared.hasOwnPage ? .deletion(.oldData) : .reimport)
        } else if ICloudResetRun.shared.isRunning {
            present(from: presenter, entry: .deletion(.reset))
        } else {
            return false
        }
        return true
    }

    #if DEBUG
        @discardableResult
        static func presentPreview(from presenter: UIViewController, scenario: MigrationFlowPreviewScenario) -> MigrationFlow {
            let entry: Entry = scenario == .intro ? .intro : .progress
            let flow = MigrationFlow(entry: entry, previewSnapshot: scenario.snapshot)
            flow.presentModally(from: presenter, root: flow.makeRootController())
            return flow
        }
    #endif

    private func makeRootController() -> UIViewController {
        switch entry {
        case .intro:
            return MigrationIntroPage(flow: self)
        case .progress, .reimport:
            #if DEBUG
                let page = MigrationProgressPage(flow: self, isReimport: entry == .reimport, previewSnapshot: previewSnapshot)
                if previewSnapshot != nil, let scenario = MigrationFlowPreviewScenario.current { page.preview(scenario) }
                return page
            #else
                return MigrationProgressPage(flow: self, isReimport: entry == .reimport)
            #endif
        case let .deletion(kind):
            return DeletionPage(flow: self, kind: kind)
        }
    }

    private func presentModally(from presenter: UIViewController, root: UIViewController) {
        let nav = WelcomeNavigationController(rootViewController: root).with {
            $0.isModalInPresentation = true
            $0.navigationBar.prefersLargeTitles = false
            $0.view.backgroundColor = WelcomeFlow.groupedBackground
            $0.view.tintColor = .accent
            $0.navigationBar.tintColor = .accent
        }
        navigation = nav
        // Taller than the welcome pages: everything of the finished page is in view.
        let preferredSize = CGSize(width: WelcomeFlow.preferredSize.width, height: 720)
        #if targetEnvironment(macCatalyst)
            let container = AlertBaseController(
                rootViewController: nav,
                preferredWidth: preferredSize.width,
                preferredHeight: preferredSize.height,
            ).with {
                $0.shouldDismissWhenTappedAround = false
                $0.shouldDismissWhenEscapeKeyPressed = false
                $0.isModalInPresentation = true
            }
        #else
            let container: UIViewController = nav
            nav.modalTransitionStyle = .coverVertical
            nav.modalPresentationStyle = .formSheet
            nav.pinnedPreferredContentSize = preferredSize
        #endif
        self.container = container
        Self.activeFlow = self
        presenter.present(container, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func beginMigrationFromIntro() {
        #if DEBUG
            if let previewSnapshot {
                let page = MigrationProgressPage(flow: self, isReimport: false, previewSnapshot: previewSnapshot)
                pushProgressPage(page)
                return
            }
        #endif
        let page = MigrationProgressPage(flow: self, isReimport: false)
        pushProgressPage(page)
        DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
    }

    private func pushProgressPage(_ page: MigrationProgressPage) {
        guard let navigation else { return }
        let animated = !UIAccessibility.isReduceMotionEnabled
        navigation.setNavigationBarHidden(false, animated: animated)
        navigation.pushViewController(page, animated: animated)
    }

    func dismiss(completion: (() -> Void)? = nil) {
        guard !finished else { return }
        finished = true
        if Self.activeFlow === self { Self.activeFlow = nil }
        container?.dismiss(animated: !UIAccessibility.isReduceMotionEnabled, completion: completion)
    }

    /// What is to be deleted has to be moved first: its page takes the place of this one.
    func migrateInstead() {
        guard let presenter = container?.presentingViewController else { return dismiss() }
        dismiss {
            DataAreaMigrationCoordinator.shared.endSessionOverBeforeCheck()
            Self.present(from: presenter, entry: .reimport)
        }
    }

    /// The finishing button of the completed page. Every other way out only closes the page, and so does this one while
    /// something is still to come.
    func finish() {
        OldDataDeletionRun.shared.endFinished()
        #if DEBUG
            if previewSnapshot != nil { return dismiss() }
        #endif
        DataAreaMigrationCoordinator.shared.endFinishedSession()
        dismiss()
    }

    /// "Later": into the app. The migration goes on by itself, and neither its page nor the one for new users comes up again.
    func putOff() {
        #if DEBUG
            if previewSnapshot != nil { return dismiss() }
        #endif
        DataAreaMigrationCoordinator.shared.putOff()
        WelcomeExperience.markPresented()
        dismiss()
    }

    func performRetryFailedItems() {
        #if DEBUG
            if previewSnapshot != nil { return }
        #endif
        DataAreaMigrationCoordinator.shared.prepareForRetry(isReimport: false)
        Task {
            do {
                _ = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
            } catch {
                Logger.app.errorFile("[MigrationFlow] manual retry failed: \(error.logCode)")
            }
        }
    }

    func performTryAgain(isReimport: Bool) {
        #if DEBUG
            if previewSnapshot != nil { return }
        #endif
        DataAreaMigrationCoordinator.shared.prepareForRetry(isReimport: isReimport)
        Task {
            await DataAreaMigrationCoordinator.shared.retryFromFlow(isReimport: isReimport)
        }
    }
}
