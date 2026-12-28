import Foundation
import Storage
import UIKit

final class DisposableExporter: NSObject {
    enum RunMode { case file, text }

    @MainActor private static var activeExporters: [UUID: DisposableExporter] = [:]
    private let identifier = UUID()
    private let items: [URL]
    private let cleanupTargets: [URL]
    private let title: String?

    init(deletableItem: URL, title: String.LocalizationValue? = nil) {
        items = [deletableItem]
        cleanupTargets = [deletableItem]
        self.title = title.map { String(localized: $0) }
        super.init()
    }

    init(deletableItems: [URL], cleanupURLs: [URL]? = nil, title: String.LocalizationValue? = nil) {
        items = deletableItems
        cleanupTargets = cleanupURLs ?? deletableItems
        self.title = title.map { String(localized: $0) }
        super.init()
    }

    convenience init(
        data: Data,
        name: String = UUID().uuidString,
        pathExtension: String,
        title: String.LocalizationValue? = nil,
    ) {
        let tempURL = disposableResourcesDir.appendingPathComponent(name).appendingPathExtension(pathExtension)
        try? FileManager.default.createDirectory(at: disposableResourcesDir, withIntermediateDirectories: true)
        try? data.write(to: tempURL)
        self.init(deletableItem: tempURL, title: title)
    }

    static func make(
        files: [(data: Data, name: String, pathExtension: String)],
        title: String.LocalizationValue? = nil,
    ) -> DisposableExporter? {
        guard !files.isEmpty else { return nil }
        let stagingDir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        guard (try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)) != nil else {
            return nil
        }

        var stagedURLs: [URL] = []
        var usedNames: Set<String> = []
        for (index, file) in files.enumerated() {
            let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent
            let base = (stripped.isEmpty ? "File-\(index + 1)" : stripped).sanitizedFileName
            let ext = file.pathExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            var candidateName = ext.isEmpty ? base : "\(base).\(ext)"
            var suffix = 2
            while usedNames.contains(candidateName.lowercased()) {
                candidateName = ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)"
                suffix += 1
            }
            usedNames.insert(candidateName.lowercased())
            let url = stagingDir.appendingPathComponent(candidateName)
            if (try? file.data.write(to: url, options: .atomic)) != nil {
                stagedURLs.append(url)
            }
        }

        guard !stagedURLs.isEmpty else {
            try? FileManager.default.removeItem(at: stagingDir)
            return nil
        }
        return DisposableExporter(deletableItems: stagedURLs, cleanupURLs: [stagingDir], title: title)
    }

    /// Streams a copy of an existing file on disk into a disposable staging directory without loading
    /// the entire file into RAM, preserving `displayName` for sharing or exporting.
    static func make(
        copyingFileAt sourceURL: URL,
        displayName: String,
        title: String.LocalizationValue? = nil,
    ) -> DisposableExporter? {
        let stagingDir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        guard (try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = trimmed.isEmpty ? sourceURL.lastPathComponent : trimmed
        let ns = candidate as NSString
        if ns.pathExtension.lowercased() == "pdf", sourceURL.pathExtension.lowercased() != "pdf" {
            let stem = ns.deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            candidate = stem.isEmpty ? "Attachment.txt" : "\(stem).txt"
        }
        let fileName = ConversationPackage.sanitizedConversationFileName(candidate, fallback: "Attachment.txt")
        let destination = stagingDir.appendingPathComponent(fileName)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            return nil
        }
        return DisposableExporter(deletableItems: [destination], cleanupURLs: [stagingDir], title: title)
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
        guard let presenter, !items.isEmpty else { return cleanup() }
        Self.activeExporters[identifier] = self

        #if targetEnvironment(macCatalyst)
            if mode == .file {
                let picker = UIDocumentPickerViewController(forExporting: items)
                picker.delegate = self
                if let title { picker.title = title }
                if !presenter.presentOnTop(picker, animated: true) {
                    cleanup()
                }
                return
            }
        #endif

        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        activityVC.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in self.cleanup() }
        }
        if let popover = activityVC.popoverPresentationController {
            switch anchor {
            case let .view(toView):
                popover.sourceView = toView
                popover.sourceRect = toView.bounds
            case let .barButtonItem(item, _):
                popover.sourceItem = item
            }
        }
        if !presenter.presentOnTop(activityVC, animated: true) {
            cleanup()
        }
    }

    @MainActor
    private func cleanup() {
        for target in cleanupTargets {
            try? FileManager.default.removeItem(at: target)
        }
        Self.activeExporters.removeValue(forKey: identifier)
    }
}

extension DisposableExporter: UIDocumentPickerDelegate {
    #if targetEnvironment(macCatalyst)
        func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt _: [URL]) { cleanup() }
        func documentPickerWasCancelled(_: UIDocumentPickerViewController) { cleanup() }
    #endif
}
