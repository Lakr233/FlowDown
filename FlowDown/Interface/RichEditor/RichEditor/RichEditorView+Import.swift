import AlertController
import Foundation
import PDFKit
import PhotosUI
import ScrubberKit
import UIKit
import UniformTypeIdentifiers

extension RichEditorView {
    func presentSpeechRecognition() {
        let controller = SimpleSpeechController()
        controller.callback = { [weak self] text in
            self?.inputEditor.set(text: (self?.inputEditor.textView.text ?? "") + text)
            self?.inputEditor.textView.becomeFirstResponder()
        }
        controller.onErrorCallback = { [weak self] in self?.delegate?.onRichEditorError($0.localizedDescription) }
        parentViewController?.present(controller, animated: true)
    }

    func openCamera() {
        guard let parent = parentViewController else { return }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            delegate?.onRichEditorError(String(localized: "Camera is not available, please grant camera permission"))
            return
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = self
        picker.allowsEditing = false
        picker.mediaTypes = ["public.image"]
        parent.present(picker, animated: true)
    }

    func openPhotoPicker() {
        var config = PHPickerConfiguration()
        config.selectionLimit = 4
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        parentViewController?.present(picker, animated: true)
    }

    func openFilePicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .image, .text, .plainText, .pdf, .audio])
        picker.delegate = self
        picker.allowsMultipleSelection = true
        parentViewController?.present(picker, animated: true)
    }

    func requestWebScrubber() {
        let alert = AlertInputViewController(
            title: "Capture Web Content",
            message: "Please paste or enter the URL here, the web content will be fetched later.",
            placeholder: "https://", text: "", cancelButtonText: "Cancel", doneButtonText: "Capture",
        ) { [weak self] text in
            guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()), url.host != nil
            else {
                self?.parentViewController?.presentOKAlert(title: "Error", message: "Please enter a valid URL.")
                return
            }
            let indicator = AlertProgressIndicatorViewController(title: "Fetching Content")
            self?.parentViewController?.present(indicator, animated: true)
            Scrubber.document(for: url) { [weak self] doc in
                Task { @MainActor in
                    indicator.dismiss(animated: true) {
                        guard let doc else {
                            self?.parentViewController?.presentOKAlert(title: "Error", message: "Failed to fetch the web content.")
                            return
                        }
                        self?.attachmentsBar.insert(item: Object.Attachment(type: .text, name: doc.title, textRepresentation: doc.textDocument))
                    }
                }
            }
        }
        parentViewController?.present(alert, animated: true)
    }

    func pasteAsAttachment() {
        let pasteboard = UIPasteboard.general
        if pasteboard.hasImages {
            if let type = pasteboard.types.first(where: { UTType($0)?.conforms(to: .image) == true }),
               let data = pasteboard.data(forPasteboardType: type), data.isImageData
            {
                process(imageData: data)
                return
            }
            if let image = pasteboard.image {
                process(image: image)
                return
            }
        }
        if let fileURL = extractURL(from: pasteboard, isFile: true) {
            process(file: fileURL)
        } else if let remoteURL = extractURL(from: pasteboard, isFile: false) {
            insertTextAttachment(content: remoteURL.absoluteString, preferredName: remoteURL.lastPathComponent.nilIfEmpty ?? remoteURL.host?.nilIfEmpty)
        } else if let text = extractText(from: pasteboard) {
            insertTextAttachment(content: text, preferredName: nil)
        } else {
            delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
        }
    }

    func insertTextAttachment(content: String, preferredName: String?) {
        guard !content.isEmpty else { return }
        let fallback = NSLocalizedString("Pasteboard", comment: "") + "-\(UUID().uuidString)"
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let parts = (preferredName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").components(separatedBy: invalid).filter { !$0.isEmpty }
        let url = storage.storageDir.appendingPathComponent(parts.isEmpty ? fallback : parts.joined(separator: "-")).appendingPathExtension("txt")
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            process(file: url)
        } catch {
            delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
        }
    }

    func process(image: UIImage) { attachImage { await Object.Attachment.makeImageAttachment(image: image, storage: $0) } }
    func process(imageData data: Data) { attachImage { await Object.Attachment.makeImageAttachment(data: data, storage: $0) } }

    private func attachImage(_ make: @escaping @MainActor (TemporaryStorage) async -> Object.Attachment?) {
        let targetStorage = storage
        Task { @MainActor [weak self] in
            let attachment = await make(targetStorage)
            guard let self else { return }
            guard let attachment else {
                delegate?.onRichEditorError(NSLocalizedString("Failed to process image.", comment: ""))
                return
            }
            guard targetStorage === storage else {
                try? FileManager.default.removeItem(at: targetStorage.absoluteURL(attachment.storageSuffix))
                return
            }
            attachmentsBar.insert(item: attachment)
        }
    }

    func process(file: URL) {
        let fileType = UTType(filenameExtension: file.pathExtension)
        if fileType?.conforms(to: .audio) == true {
            guard let parentViewController else { return }
            Indicator.progress(title: "Encoding Audio", controller: parentViewController) { completion in
                let transcode = try await AudioTranscoder.transcode(url: file)
                let attachment = try await Object.Attachment.makeAudioAttachment(transcoded: transcode, storage: self.storage, suggestedName: file.lastPathComponent)
                await completion { @MainActor in self.attachmentsBar.insert(item: attachment) }
            }
            return
        }
        if fileType?.conforms(to: .pdf) != true, let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.isImageData {
            process(imageData: data)
            return
        }
        if file.pathExtension.lowercased() == "pdf" {
            processPDF(file: file)
            return
        }
        guard let attachment = Object.Attachment(file: file, storage: storage) else {
            delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
            return
        }
        guard attachment.textRepresentation.count <= 1_000_000 else {
            try? FileManager.default.removeItem(at: storage.absoluteURL(attachment.storageSuffix))
            delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
            return
        }
        attachmentsBar.insert(item: attachment)
    }

    private func processPDF(file: URL) {
        guard let pdf = PDFDocument(url: file) else {
            delegate?.onRichEditorError(NSLocalizedString("Failed to load PDF file.", comment: ""))
            return
        }
        let pageCount = pdf.pageCount
        guard pageCount > 0 else {
            delegate?.onRichEditorError(NSLocalizedString("PDF file is empty.", comment: ""))
            return
        }
        let alert = AlertViewController(
            title: "Import PDF",
            message: "This PDF has \(pageCount) page(s). You can select whether to import it as text or convert it to images.",
        ) { [weak self] context in
            context.addAction(title: "Cancel") { context.dispose() }
            context.addAction(title: "Import Text", attribute: .accent) {
                context.dispose { [weak self] in
                    guard let self else { return }
                    let text = pdf.string ?? ""
                    guard text.count <= 1_000_000 else {
                        delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
                        return
                    }
                    attachmentsBar.insert(item: Object.Attachment(type: .text, name: file.lastPathComponent, textRepresentation: text, storageSuffix: file.lastPathComponent))
                }
            }
            context.addAction(title: "Convert to Image", attribute: .accent) {
                context.dispose { self?.convertPDFToImages(pdf) }
            }
        }
        parentViewController?.present(alert, animated: true)
    }

    private func convertPDFToImages(_ pdf: PDFDocument) {
        let pageCount = pdf.pageCount
        let indicator = AlertProgressIndicatorViewController(title: "Converting PDF")
        parentViewController?.present(indicator, animated: true) { [weak self] in
            Task { @MainActor [weak self] in
                let images = await Task.detached(priority: .userInitiated) {
                    (0 ..< pageCount).compactMap { index -> UIImage? in
                        guard let page = pdf.page(at: index) else { return nil }
                        let rect = page.bounds(for: .mediaBox)
                        return UIGraphicsImageRenderer(size: rect.size).image { context in
                            UIColor.white.set()
                            context.fill(CGRect(origin: .zero, size: rect.size))
                            context.cgContext.translateBy(x: 0, y: rect.height)
                            context.cgContext.scaleBy(x: 1, y: -1)
                            context.cgContext.translateBy(x: -rect.minX, y: -rect.minY)
                            page.draw(with: .mediaBox, to: context.cgContext)
                        }
                    }
                }.value
                indicator.dismiss(animated: true) { [weak self] in
                    guard let self else { return }
                    guard !images.isEmpty else {
                        parentViewController?.presentOKAlert(title: "Error", message: "Failed to convert PDF pages to images.")
                        return
                    }
                    images.forEach(process(image:))
                    parentViewController?.presentOKAlert(title: "Success", message: "Successfully imported \(images.count) page(s) from PDF.")
                }
            }
        }
    }

    private func extractURL(from pasteboard: UIPasteboard, isFile: Bool) -> URL? {
        if let url = ([pasteboard.url].compactMap(\.self) + (pasteboard.urls ?? [])).first(where: { $0.isFileURL == isFile }) { return url }
        let key = (isFile ? UTType.fileURL : UTType.url).identifier
        for item in pasteboard.items {
            let url = (item[key] as? URL) ?? (item[key] as? Data).flatMap { String(data: $0, encoding: .utf8) }.flatMap(URL.init(string:))
            if let url, url.isFileURL == isFile { return url }
        }
        return nil
    }

    private func extractText(from pasteboard: UIPasteboard) -> String? {
        if let string = pasteboard.string, !string.isEmpty { return string }
        for item in pasteboard.items {
            for (typeID, value) in item where UTType(typeID)?.conforms(to: .plainText) == true {
                let text = (value as? String) ?? (value as? Data).flatMap { String(data: $0, encoding: .utf8) }
                if let text, !text.isEmpty { return text }
            }
        }
        return nil
    }

    // Copies to a disposable folder removed after 30 s so background transcoding finishes reading.
    private nonisolated static func stageDisposableCopy(of url: URL) -> URL? {
        let dir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        let target = dir.appendingPathComponent(url.lastPathComponent)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              (try? FileManager.default.copyItem(at: url, to: target)) != nil
        else { return nil }
        Task.detached {
            try? await Task.sleep(for: .seconds(30))
            try? FileManager.default.removeItem(at: dir)
        }
        return target
    }

    private func setDropHighlight(_ active: Bool) {
        UIView.animate(withDuration: 0.25) { self.dropContainer.backgroundColor = active ? .accent.withAlphaComponent(0.05) : .clear }
    }
}

extension RichEditorView: UIDropInteractionDelegate {
    public func dropInteraction(_: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.localDragSession == nil && session.items.map(\.itemProvider).allSatisfy {
            !$0.hasItemConformingToTypeIdentifier(UTType.folder.identifier) && $0.hasItemConformingToTypeIdentifier(UTType.item.identifier)
        }
    }

    public func dropInteraction(_: UIDropInteraction, sessionDidUpdate _: UIDropSession) -> UIDropProposal { .init(operation: .copy) }
    public func dropInteraction(_: UIDropInteraction, sessionDidEnter _: UIDropSession) { setDropHighlight(true) }
    public func dropInteraction(_: UIDropInteraction, sessionDidExit _: any UIDropSession) { setDropHighlight(false) }
    public func dropInteraction(_: UIDropInteraction, sessionDidEnd _: UIDropSession) { setDropHighlight(false) }

    public func dropInteraction(_: UIDropInteraction, performDrop session: any UIDropSession) {
        setDropHighlight(false)
        for provider in session.items.map(\.itemProvider) {
            provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { [weak self] url, _ in
                guard let url, let target = Self.stageDisposableCopy(of: url) else { return }
                Task { @MainActor [weak self] in self?.process(file: target) }
            }
        }
    }
}

extension RichEditorView: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    public func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        if let image = info[.originalImage] as? UIImage { process(image: image) }
    }

    public func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { picker.dismiss(animated: true) }
}

extension RichEditorView: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        for provider in results.map(\.itemProvider) {
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                    guard let data else { return }
                    Task { @MainActor [weak self] in self?.process(imageData: data) }
                }
            } else {
                provider.loadObject(ofClass: UIImage.self) { [weak self] reading, _ in
                    guard let image = reading as? UIImage else { return }
                    Task { @MainActor [weak self] in self?.process(image: image) }
                }
            }
        }
    }
}

extension RichEditorView: UIDocumentPickerDelegate {
    public func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let target = Self.stageDisposableCopy(of: url) else {
                delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
                continue
            }
            process(file: target)
        }
    }
}
