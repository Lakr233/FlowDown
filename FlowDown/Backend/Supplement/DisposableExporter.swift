import Foundation
import UIKit

final class DisposableExporter: NSObject {
    enum RunMode { case file, text }

    @MainActor private static var activeExporters: [UUID: DisposableExporter] = [:]
    private let identifier = UUID()
    private let deletableItem: URL
    private let title: String?

    init(deletableItem: URL, title: String.LocalizationValue? = nil) {
        self.deletableItem = deletableItem
        self.title = title.map { String(localized: $0) }
        super.init()
    }

    convenience init(data: Data, name: String = UUID().uuidString, pathExtension: String, title: String.LocalizationValue? = nil) {
        let tempURL = disposableResourcesDir.appendingPathComponent(name).appendingPathExtension(pathExtension)
        try? FileManager.default.createDirectory(at: disposableResourcesDir, withIntermediateDirectories: true)
        try? data.write(to: tempURL)
        self.init(deletableItem: tempURL, title: title)
    }

    private enum Anchor {
        case view(UIView)
        case barButtonItem(UIBarButtonItem, presenter: UIViewController)
    }

    func run(anchor toView: UIView, mode: RunMode = .file) {
        Task { @MainActor in self.runMainActor(anchor: .view(toView), mode: mode) }
    }

    func run(anchor barButtonItem: UIBarButtonItem, presenter: UIViewController, mode: RunMode = .file) {
        Task { @MainActor in self.runMainActor(anchor: .barButtonItem(barButtonItem, presenter: presenter), mode: mode) }
    }

    @MainActor
    private func runMainActor(anchor: Anchor, mode: RunMode) {
        let presenter: UIViewController? = switch anchor {
        case let .view(view): view.parentViewController
        case let .barButtonItem(_, vc): vc
        }
        guard let presenter else { return cleanup() }
        Self.activeExporters[identifier] = self

        #if targetEnvironment(macCatalyst)
            if mode == .file {
                let picker = UIDocumentPickerViewController(forExporting: [deletableItem])
                picker.delegate = self
                if let title { picker.title = title }
                presenter.present(picker, animated: true)
                return
            }
        #endif

        let activityVC = UIActivityViewController(activityItems: [deletableItem], applicationActivities: nil)
        activityVC.completionWithItemsHandler = { _, _, _, _ in self.cleanup() }
        if let popover = activityVC.popoverPresentationController {
            switch anchor {
            case let .view(toView):
                popover.sourceView = toView
                popover.sourceRect = toView.bounds
            case let .barButtonItem(item, _):
                popover.sourceItem = item
            }
        }
        presenter.present(activityVC, animated: true)
    }

    @MainActor
    private func cleanup() {
        try? FileManager.default.removeItem(at: deletableItem)
        Self.activeExporters.removeValue(forKey: identifier)
    }
}

extension DisposableExporter: UIDocumentPickerDelegate {
    #if targetEnvironment(macCatalyst)
        func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt _: [URL]) { cleanup() }
        func documentPickerWasCancelled(_: UIDocumentPickerViewController) { cleanup() }
    #endif
}
