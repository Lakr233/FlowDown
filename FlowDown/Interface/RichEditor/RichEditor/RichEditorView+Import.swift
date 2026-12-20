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

    @discardableResult
    func importMessageAttachment(_ item: Object.Attachment) -> Object.Attachment? {
        guard delegate?.onRichEditorIsReadOnly() != true, !toolApproval.isPresenting else { return nil }
        switch item.type {
        case .image:
            let rawData = item.imageRepresentation.isEmpty ? item.previewImage : item.imageRepresentation
            guard !rawData.isEmpty else {
                delegate?.onRichEditorError(NSLocalizedString("Failed to process image.", comment: ""))
                return nil
            }
            let suffixExt = URL(fileURLWithPath: item.storageSuffix).pathExtension
            let ext = suffixExt.isEmpty ? "png" : suffixExt
            let previewData = item.previewImage.isEmpty
                ? (ImageAttachmentProcessor.previewData(for: rawData) ?? rawData)
                : item.previewImage
            guard let newSuffix = try? storage.write(rawData, fileExtension: ext) else {
                delegate?.onRichEditorError(NSLocalizedString("Failed to process image.", comment: ""))
                return nil
            }
            let imported = Object.Attachment(
                type: .image,
                name: item.name,
                previewImage: previewData,
                imageRepresentation: rawData,
                textRepresentation: item.textRepresentation,
                storageSuffix: newSuffix,
            )
            attachmentsBar.insert(item: imported)
            return imported

        case .audio:
            guard !item.imageRepresentation.isEmpty else {
                delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
                return nil
            }
            let suffixExt = URL(fileURLWithPath: item.storageSuffix).pathExtension
            let ext = suffixExt.isEmpty ? "m4a" : suffixExt
            guard let newSuffix = try? storage.write(item.imageRepresentation, fileExtension: ext) else {
                delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
                return nil
            }
            let imported = Object.Attachment(
                type: .audio,
                name: item.name,
                previewImage: item.previewImage,
                imageRepresentation: item.imageRepresentation,
                textRepresentation: item.textRepresentation,
                storageSuffix: newSuffix,
            )
            attachmentsBar.insert(item: imported)
            return imported

        case .text:
            let rawData = Data(item.textRepresentation.utf8)
            let nameExt = URL(fileURLWithPath: item.name).pathExtension
            let suffixExt = URL(fileURLWithPath: item.storageSuffix).pathExtension
            let ext = !nameExt.isEmpty ? nameExt : (!suffixExt.isEmpty ? suffixExt : "txt")
            guard let newSuffix = try? storage.write(rawData, fileExtension: ext) else {
                delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
                return nil
            }
            let imported = Object.Attachment(
                type: .text,
                name: item.name,
                previewImage: item.previewImage,
                imageRepresentation: Data(),
                textRepresentation: item.textRepresentation,
                storageSuffix: newSuffix,
            )
            attachmentsBar.insert(item: imported)
            return imported
        }
    }

    func handleDroppedText(_ text: String) {
        guard !text.isEmpty, delegate?.onRichEditorIsReadOnly() != true, !toolApproval.isPresenting else { return }
        if EditorBehavior.pasteLargeTextContentAsFile, text.count > 512 {
            insertTextAttachment(content: text, preferredName: nil)
            return
        }
        let existing = inputEditor.textView.text ?? ""
        let updated = existing.isEmpty ? text : existing + text
        inputEditor.set(text: updated)
        handleTextChanged(updated)
    }

    private func attachImage(_ make: @escaping @MainActor (TemporaryStorage) async -> Object.Attachment?) {
        Task { @MainActor [weak self] in
            await self?.attachImageSerialized(make)
        }
    }

    private func attachImageSerialized(_ make: @escaping @MainActor (TemporaryStorage) async -> Object.Attachment?) async {
        let targetStorage = storage
        let attachment = await make(targetStorage)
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

    func process(file: URL) {
        let fileType = UTType(filenameExtension: file.pathExtension)
        if fileType?.conforms(to: .audio) == true || fileType?.conforms(to: .pdf) == true || file.pathExtension.lowercased() == "pdf" {
            importQueue.enqueue { [weak self] in
                await self?.processFileSerialized(file, cleanupDir: nil)
            }
            return
        }
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.isImageData {
            process(imageData: data)
            return
        }
        importPlainTextFile(file)
    }

    func processFileSerialized(_ file: URL, cleanupDir: URL?) async {
        defer {
            if let cleanupDir {
                try? FileManager.default.removeItem(at: cleanupDir)
            }
        }
        guard delegate?.onRichEditorIsReadOnly() != true else { return }
        let fileType = UTType(filenameExtension: file.pathExtension)
        if fileType?.conforms(to: .audio) == true {
            await transcodeAndAttachAudioSerialized(file: file)
            return
        }
        if fileType?.conforms(to: .pdf) != true,
           let data = try? Data(contentsOf: file, options: .mappedIfSafe),
           data.isImageData
        {
            await attachImageSerialized { await Object.Attachment.makeImageAttachment(data: data, storage: $0) }
            return
        }
        if fileType?.conforms(to: .pdf) == true || file.pathExtension.lowercased() == "pdf" {
            await processPDFSerialized(file: file)
            return
        }
        importPlainTextFile(file)
    }

    private func importPlainTextFile(_ file: URL) {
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

    private func transcodeAndAttachAudioSerialized(file: URL) async {
        let targetStorage = storage
        guard let presenter = parentViewController?.topPresentableController else {
            do {
                let transcode = try await Task.detached(priority: .userInitiated) {
                    try await AudioTranscoder.transcode(url: file)
                }.value
                let attachment = try await Object.Attachment.makeAudioAttachment(
                    transcoded: transcode,
                    storage: targetStorage,
                    suggestedName: file.lastPathComponent,
                )
                guard targetStorage === storage else {
                    try? FileManager.default.removeItem(at: targetStorage.absoluteURL(attachment.storageSuffix))
                    return
                }
                attachmentsBar.insert(item: attachment)
            } catch {
                delegate?.onRichEditorError(error.localizedDescription)
            }
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alert = AlertProgressIndicatorViewController(title: "Encoding Audio")
            let presented = presenter.presentOnTop(alert, animated: true) { [weak self, weak presenter] in
                Task { @MainActor [weak self, weak presenter] in
                    var caughtError: Error?
                    var attachment: Object.Attachment?
                    do {
                        let transcode = try await Task.detached(priority: .userInitiated) {
                            try await AudioTranscoder.transcode(url: file)
                        }.value
                        attachment = try await Object.Attachment.makeAudioAttachment(
                            transcoded: transcode,
                            storage: targetStorage,
                            suggestedName: file.lastPathComponent,
                        )
                    } catch {
                        caughtError = error
                    }
                    await withCheckedContinuation { (dismissCont: CheckedContinuation<Void, Never>) in
                        alert.dismiss(animated: true) { dismissCont.resume() }
                    }
                    if let attachment, let self {
                        if targetStorage === self.storage {
                            self.attachmentsBar.insert(item: attachment)
                        } else {
                            try? FileManager.default.removeItem(at: targetStorage.absoluteURL(attachment.storageSuffix))
                        }
                    } else if let caughtError {
                        if let presenter {
                            await Self.presentAlertAndWait(
                                on: presenter,
                                title: "Error",
                                message: "An error occurred: \(caughtError.localizedDescription)",
                            )
                        } else {
                            self?.delegate?.onRichEditorError(caughtError.localizedDescription)
                        }
                    }
                    continuation.resume()
                }
            }
            if !presented {
                continuation.resume()
            }
        }
    }

    private enum PDFImportChoice {
        case cancel
        case importText
        case convertToImages
    }

    @MainActor
    private final class ResumeGate<Value> {
        private var continuation: CheckedContinuation<Value, Never>?

        init(_ continuation: CheckedContinuation<Value, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: Value) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    private func processPDFSerialized(file: URL) async {
        let targetStorage = storage
        guard let pdf = PDFDocument(url: file) else {
            delegate?.onRichEditorError(NSLocalizedString("Failed to load PDF file.", comment: ""))
            return
        }
        let pageCount = pdf.pageCount
        guard pageCount > 0 else {
            delegate?.onRichEditorError(NSLocalizedString("PDF file is empty.", comment: ""))
            return
        }
        guard let presenter = parentViewController?.topPresentableController else { return }

        let choice: PDFImportChoice = await withCheckedContinuation { continuation in
            let gate = ResumeGate(continuation)
            let alert = AlertViewController(
                title: "Import PDF",
                message: "This PDF has \(pageCount) page(s). You can select whether to import it as text or convert it to images.",
            ) { context in
                context.addAction(title: "Cancel") {
                    context.dispose { gate.resume(.cancel) }
                }
                context.addAction(title: "Import Text", attribute: .accent) {
                    context.dispose { gate.resume(.importText) }
                }
                context.addAction(title: "Convert to Image", attribute: .accent) {
                    context.dispose { gate.resume(.convertToImages) }
                }
            }
            if !presenter.presentOnTop(alert, animated: true) {
                gate.resume(.cancel)
            }
        }

        guard targetStorage === storage else { return }

        switch choice {
        case .cancel:
            return
        case .importText:
            let text = pdf.string ?? ""
            guard text.count <= 1_000_000 else {
                delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
                return
            }
            attachmentsBar.insert(item: Object.Attachment(type: .text, name: file.lastPathComponent, textRepresentation: text, storageSuffix: file.lastPathComponent))
        case .convertToImages:
            await convertPDFToImagesSerialized(pdf, targetStorage: targetStorage)
        }
    }

    private func convertPDFToImagesSerialized(_ pdf: PDFDocument, targetStorage: TemporaryStorage) async {
        let pageCount = pdf.pageCount
        guard let presenter = parentViewController?.topPresentableController else { return }

        let images: [UIImage] = await withCheckedContinuation { continuation in
            let indicator = AlertProgressIndicatorViewController(title: "Converting PDF")
            let presented = presenter.presentOnTop(indicator, animated: true) {
                Task { @MainActor in
                    let rendered = await Task.detached(priority: .userInitiated) {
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
                    await withCheckedContinuation { (dismissCont: CheckedContinuation<Void, Never>) in
                        indicator.dismiss(animated: true) { dismissCont.resume() }
                    }
                    continuation.resume(returning: rendered)
                }
            }
            if !presented {
                continuation.resume(returning: [])
            }
        }

        guard targetStorage === storage else { return }
        guard !images.isEmpty else {
            await Self.presentAlertAndWait(on: presenter, title: "Error", message: "Failed to convert PDF pages to images.")
            return
        }
        for image in images {
            guard targetStorage === storage else { return }
            await attachImageSerialized { await Object.Attachment.makeImageAttachment(image: image, storage: $0) }
        }
        guard targetStorage === storage else { return }
        await Self.presentAlertAndWait(on: presenter, title: "Success", message: "Successfully imported \(images.count) page(s) from PDF.")
    }

    private static func presentAlertAndWait(
        on presenter: UIViewController,
        title: String.LocalizationValue,
        message: String.LocalizationValue,
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ResumeGate(continuation)
            let alert = AlertViewController(title: title, message: message) { context in
                context.addAction(title: "OK", attribute: .accent) {
                    context.dispose { gate.resume(()) }
                }
            }
            if !presenter.presentOnTop(alert, animated: true) {
                gate.resume(())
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

    private struct StagedImport: Sendable {
        let fileURL: URL
        let cleanupDir: URL
    }

    private nonisolated static func stageDisposableCopy(of url: URL) -> StagedImport? {
        let dir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        let target = dir.appendingPathComponent(url.lastPathComponent)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              (try? FileManager.default.copyItem(at: url, to: target)) != nil
        else { return nil }
        return StagedImport(fileURL: target, cleanupDir: dir)
    }

    private nonisolated static func stageFolderImports(from folderURL: URL) -> (staged: [StagedImport], truncated: Bool, empty: Bool) {
        let collected = MenuDragDrop.collectImportableFiles(
            from: folderURL,
            maxCount: MenuDragDrop.maxFolderDropFileCount,
        )
        let staged = collected.files.compactMap(Self.stageDisposableCopy(of:))
        return (staged, collected.truncated, collected.files.isEmpty)
    }

    private func enqueueFolderImports(_ result: (staged: [StagedImport], truncated: Bool, empty: Bool)) {
        if result.empty {
            delegate?.onRichEditorError(String(localized: "No importable files found in folder."))
            return
        }
        for item in result.staged {
            importQueue.enqueue { [weak self] in
                await self?.processFileSerialized(item.fileURL, cleanupDir: item.cleanupDir)
            }
        }
        if result.truncated {
            importQueue.enqueue { [weak self] in
                guard let self else { return }
                Indicator.present(
                    title: "Imported first \(MenuDragDrop.maxFolderDropFileCount) files",
                    preset: .done,
                    referencingView: self,
                )
            }
        }
    }

    private func setDropHighlight(_ active: Bool, for interaction: UIDropInteraction) {
        let key = ObjectIdentifier(interaction)
        if active {
            activeDropInteractions.insert(key)
        } else {
            activeDropInteractions.remove(key)
        }
        let highlighted = !activeDropInteractions.isEmpty
        UIView.animate(withDuration: 0.25) {
            self.dropContainer.backgroundColor = highlighted ? .accent.withAlphaComponent(0.05) : .clear
        }
    }

    private func clearAllDropHighlights() {
        activeDropInteractions.removeAll()
        UIView.animate(withDuration: 0.25) {
            self.dropContainer.backgroundColor = .clear
        }
    }
}

extension RichEditorView: UIDropInteractionDelegate {
    public func dropInteraction(_: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        guard delegate?.onRichEditorIsReadOnly() != true, !toolApproval.isPresenting else { return false }
        let payload = MenuHost.chatInputDropPayload(for: session)
        let proposal = MenuDragDrop.propose(payload: payload, destination: .chatInput(isReadOnly: false))
        return proposal.operation == .copy || proposal.operation == .move
    }

    public func dropInteraction(_: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        let isReadOnly = delegate?.onRichEditorIsReadOnly() == true || toolApproval.isPresenting
        let payload = MenuHost.chatInputDropPayload(for: session)
        let proposal = MenuDragDrop.propose(payload: payload, destination: .chatInput(isReadOnly: isReadOnly))
        return MenuHost.dropProposal(from: proposal)
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter _: UIDropSession) {
        setDropHighlight(true, for: interaction)
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit _: any UIDropSession) {
        setDropHighlight(false, for: interaction)
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd _: UIDropSession) {
        setDropHighlight(false, for: interaction)
    }

    public func dropInteraction(_: UIDropInteraction, performDrop session: any UIDropSession) {
        clearAllDropHighlights()
        guard delegate?.onRichEditorIsReadOnly() != true, !toolApproval.isPresenting else { return }

        let localAttachments = MenuHost.localDraggedAttachments(in: session)
        if !localAttachments.isEmpty {
            var insertedAny = false
            for dragged in localAttachments {
                if importMessageAttachment(dragged.item) != nil {
                    insertedAny = true
                }
            }
            if insertedAny {
                Indicator.present(title: "Added", preset: .done, referencingView: self)
            }
            return
        }

        for provider in session.items.map(\.itemProvider) {
            if provider.hasItemConformingToTypeIdentifier(UTType.folder.identifier) {
                provider.loadFileRepresentation(forTypeIdentifier: UTType.folder.identifier) { [weak self] url, _ in
                    guard let url else { return }
                    let result = Self.stageFolderImports(from: url)
                    Task { @MainActor [weak self] in
                        guard let self else {
                            result.staged.forEach { try? FileManager.default.removeItem(at: $0.cleanupDir) }
                            return
                        }
                        enqueueFolderImports(result)
                    }
                }
            } else if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                      !provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                      provider.canLoadObject(ofClass: NSString.self) || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            {
                if provider.canLoadObject(ofClass: NSString.self) {
                    _ = provider.loadObject(ofClass: NSString.self) { [weak self] reading, _ in
                        guard let text = reading as? String else { return }
                        Task { @MainActor [weak self] in
                            self?.importQueue.enqueue { [weak self] in
                                self?.handleDroppedText(text)
                            }
                        }
                    }
                } else {
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.plainText.identifier) { [weak self] data, _ in
                        guard let data, let text = String(data: data, encoding: .utf8) else { return }
                        Task { @MainActor [weak self] in
                            self?.importQueue.enqueue { [weak self] in
                                self?.handleDroppedText(text)
                            }
                        }
                    }
                }
            } else if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                      provider.canLoadObject(ofClass: UIImage.self) || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                        guard let data, !data.isEmpty else { return }
                        Task { @MainActor [weak self] in
                            self?.importQueue.enqueue { [weak self] in
                                await self?.attachImageSerialized { await Object.Attachment.makeImageAttachment(data: data, storage: $0) }
                            }
                        }
                    }
                } else {
                    _ = provider.loadObject(ofClass: UIImage.self) { [weak self] reading, _ in
                        guard let image = reading as? UIImage else { return }
                        Task { @MainActor [weak self] in
                            self?.importQueue.enqueue { [weak self] in
                                await self?.attachImageSerialized { await Object.Attachment.makeImageAttachment(image: image, storage: $0) }
                            }
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
                provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { [weak self] url, _ in
                    guard let url else { return }
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                        let result = Self.stageFolderImports(from: url)
                        Task { @MainActor [weak self] in
                            guard let self else {
                                result.staged.forEach { try? FileManager.default.removeItem(at: $0.cleanupDir) }
                                return
                            }
                            enqueueFolderImports(result)
                        }
                        return
                    }
                    guard let staged = Self.stageDisposableCopy(of: url) else { return }
                    Task { @MainActor [weak self] in
                        guard let self else {
                            try? FileManager.default.removeItem(at: staged.cleanupDir)
                            return
                        }
                        importQueue.enqueue { [weak self] in
                            await self?.processFileSerialized(staged.fileURL, cleanupDir: staged.cleanupDir)
                        }
                    }
                }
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
            guard let staged = Self.stageDisposableCopy(of: url) else {
                delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
                continue
            }
            importQueue.enqueue { [weak self] in
                await self?.processFileSerialized(staged.fileURL, cleanupDir: staged.cleanupDir)
            }
        }
    }
}
