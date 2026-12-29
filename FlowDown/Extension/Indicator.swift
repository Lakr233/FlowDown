import AlertController
import Foundation
import SafariServices
import SPIndicator
import Storage
import UIKit

enum Indicator {
    typealias CompletionCallback = (@MainActor () async -> Void) async -> Void
    typealias ProgressCallback = @MainActor (String) -> Void

    /// Optional test observer notified on the main actor with the localized title and message passed to `present`.
    @MainActor static var presentObserver: ((String, String?) -> Void)?
    /// Optional test observer notified on the main actor when an `Indicator.progress` task throws an error.
    @MainActor static var progressErrorObserver: ((Error) -> Void)?

    static func present(
        title: String.LocalizationValue,
        message: String.LocalizationValue? = nil,
        preset: SPIndicatorIconPreset = .done,
        referencingView: UIView? = nil,
    ) {
        let show: @MainActor () -> Void = {
            let titleText = String(localized: title)
            let messageText = message.map { String(localized: $0) }
            presentObserver?(titleText, messageText)
            #if !targetEnvironment(macCatalyst)
                let view = SafeAreaIndicatorView(title: titleText, message: messageText, preset: preset)
            #else
                let view = SPIndicatorView(title: titleText, message: messageText, preset: preset)
            #endif
            view.presentWindow = referencingView as? UIWindow ?? referencingView?.window
            view.present(haptic: .success, completion: nil)
        }
        if Thread.isMainThread { MainActor.assumeIsolated { show() } } else { Task { @MainActor in show() } }
    }

    #if !targetEnvironment(macCatalyst)
        static func safeHorizontalCenterX(bounds: CGRect, safeAreaInsets: UIEdgeInsets) -> CGFloat {
            bounds.minX + safeAreaInsets.left + max(0, bounds.width - safeAreaInsets.left - safeAreaInsets.right) / 2
        }
    #endif

    static func progress(
        title: String.LocalizationValue, message: String.LocalizationValue? = nil,
        controller: UIViewController, completionExecutor: @escaping (CompletionCallback) async throws -> Void,
    ) {
        progress(title: title, message: message, controller: controller) { _, completion in try await completionExecutor(completion) }
    }

    static func progress(
        title: String.LocalizationValue, message: String.LocalizationValue? = nil,
        controller: UIViewController, completionExecutor: @escaping (@escaping ProgressCallback, CompletionCallback) async throws -> Void,
    ) {
        Task { @MainActor in
            let alert = AlertProgressIndicatorViewController(title: title, message: message ?? "")
            controller.present(alert, animated: true) {
                Task.detached(priority: .userInitiated) { await runProgressTask(on: controller, alert: alert, operation: completionExecutor) }
            }
        }
    }

    /// Shows a progress with a Cancel while `work` runs. A tap closes it at once, and cancels the task `work` runs in; this
    /// returns when `work` has ended. `indicator`: instead of the spinner.
    @MainActor
    static func cancellable<Value: Sendable>(
        title: String.LocalizationValue, on controller: UIViewController, indicator: UIView? = nil,
        work: @escaping @Sendable (CoordinationCanceller) async -> Value,
    ) async -> Value {
        let canceller = CoordinationCanceller()
        let task = Task.detached(priority: .userInitiated) { await work(canceller) }
        let alert = AlertViewController(title: title) { context in
            context.addAction(title: "Cancel") {
                canceller.cancel()
                task.cancel()
                context.dispose()
            }
        }
        // The alert made for a progress has no buttons, so the one with a button gets the progress, right above it.
        if let rows = alert.contentView.subviews.flatMap(\.subviews).compactMap({ $0 as? UIStackView }).first {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            rows.insertArrangedSubview(indicator ?? spinner, at: max(0, rows.arrangedSubviews.count - 1))
        }
        controller.presentOnTop(alert)
        let value = await task.value
        // Not while it comes or goes, nor before another message on top of it is closed.
        while alert.isBeingPresented || alert.isBeingDismissed || alert.presentedViewController != nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard alert.presentingViewController != nil else { return value }
        await withCheckedContinuation { done in alert.dismiss(animated: true) { done.resume() } }
        return value
    }

    /// Shows a web page; other schemes are ignored, since opening them could route back into this or another app.
    static func present(_ url: URL, referencedView: UIView?) {
        guard url.isWebLink else {
            Logger.ui.infoFile("refused to present a non-web URL")
            return
        }
        #if targetEnvironment(macCatalyst)
            UIApplication.shared.open(url)
        #else
            let safari = SFSafariViewController(url: url).with {
                $0.modalPresentationStyle = .formSheet
                $0.preferredContentSize = CGSize(width: 555, height: 555)
            }
            referencedView?.parentViewController?.present(safari, animated: true)
        #endif
    }

    @MainActor
    static func present(_ error: Error, on controller: UIViewController) {
        let errorAlert = AlertViewController(title: "Error", message: "An error occurred: \(error.localizedDescription)") { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) { context.dispose() }
        }
        controller.present(errorAlert, animated: true)
    }

    private static func runProgressTask(
        on controller: UIViewController, alert: AlertProgressIndicatorViewController,
        operation: @escaping @Sendable (@escaping ProgressCallback, CompletionCallback) async throws -> Void,
    ) async {
        var capturedError: Error?
        let completion: CompletionCallback = { @MainActor callerCompletion in
            await withCheckedContinuation { cont in alert.dismiss(animated: true) { cont.resume() } }
            if let error = capturedError {
                progressErrorObserver?(error)
                present(error, on: controller)
            }
            await callerCompletion()
        }
        do { try await operation({ alert.progressContext.purpose(message: $0) }, completion) }
        catch {
            capturedError = error
            await completion {}
        }
    }
}

#if !targetEnvironment(macCatalyst)
    private final class SafeAreaIndicatorView: SPIndicatorView {
        override func present(duration: TimeInterval, haptic: SPIndicatorHaptic = .success, completion: (() -> Void)? = nil) {
            super.present(duration: duration, haptic: haptic, completion: completion)
            alignHorizontallyToSafeArea()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            alignHorizontallyToSafeArea()
        }

        private func alignHorizontallyToSafeArea() {
            guard let container = presentWindow ?? superview else { return }
            center.x = Indicator.safeHorizontalCenterX(bounds: container.bounds, safeAreaInsets: container.safeAreaInsets)
        }
    }
#endif
