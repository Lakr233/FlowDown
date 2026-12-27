import AlertController
import Foundation
import PDFKit
import PhotosUI
import ScrubberKit
import UIKit
import UniformTypeIdentifiers

extension RichEditorView {
    /// The person is about to add something: what a Shortcut asked to send does not go out behind the picker.
    private func dropPendingSend() { ShortcutPendingSendCoordinator.shared.consumePendingSend(for: storage.id) }

    func presentSpeechRecognition() {
        dropPendingSend()
        let controller = SimpleSpeechController()
        controller.callback = { [weak self] text in
            self?.inputEditor.set(text: (self?.inputEditor.textView.text ?? "") + text)
            self?.inputEditor.textView.becomeFirstResponder()
        }
        controller.onErrorCallback = { [weak self] in self?.delegate?.onRichEditorError($0.localizedDescription) }
        parentViewController?.present(controller, animated: true)
    }

    func openCamera() {
        dropPendingSend()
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
        dropPendingSend()
        var config = PHPickerConfiguration()
        config.selectionLimit = 4
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        parentViewController?.present(picker, animated: true)
    }

    func openFilePicker() {
        dropPendingSend()
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .image, .text, .plainText, .pdf, .audio])
        picker.delegate = self
        picker.allowsMultipleSelection = true
        parentViewController?.present(picker, animated: true)
    }

    func requestWebScrubber() {
        dropPendingSend()
        let target = storage
        let alert = AlertInputViewController(
            title: "Capture Web Content",
            message: "Please paste or enter the URL here, the web content will be fetched later.",
            placeholder: "https://", text: "", cancelButtonText: "Cancel", doneButtonText: "Capture",
        ) { [weak self] text in
            guard let self else { return }
            guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()), url.host != nil
            else {
                self.presentSimpleOKAlertOnTop(title: "Error", message: "Please enter a valid URL.")
                return
            }
            let indicator = AlertProgressIndicatorViewController(title: "Fetching Content")
            let presentedIndicator = self.parentViewController?.presentOnTop(indicator, animated: true) ?? false
            Scrubber.document(for: url) { [weak self] doc in
                Task { @MainActor [weak self] in
                    let finish: @MainActor () -> Void = { [weak self] in
                        guard let self else { return }
                        guard let doc else {
                            self.presentSimpleOKAlertOnTop(title: "Error", message: "Failed to fetch the web content.")
                            return
                        }
                        self.importWebScrubberDocument(title: doc.title, content: doc.textDocument, into: target)
                    }
                    if presentedIndicator {
                        indicator.dismiss(animated: true) {
                            Task { @MainActor in finish() }
                        }
                    } else {
                        finish()
                    }
                }
            }
        }
        parentViewController?.presentOnTop(alert, animated: true)
    }

    func importWebScrubberDocument(title: String, content: String, into target: TemporaryStorage? = nil) {
        let target = target ?? storage
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedTitle.isEmpty ? "Web Content.txt" : trimmedTitle
        do {
            let attachment = try Object.Attachment.makeTextAttachment(text: content, name: displayName, storage: target)
            insert(attachment, into: target)
            if attachment.hasReadableFullTextOriginal {
                scheduleLargeTextToolAlertIfNeeded(for: target)
            }
        } catch LargeTextAttachmentProcessor.Error.textTooLong {
            delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
        } catch {
            delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
        }
    }

    private func presentSimpleOKAlertOnTop(title: String.LocalizationValue, message: String.LocalizationValue) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) { context.dispose() }
        }
        parentViewController?.presentOnTop(alert, animated: true)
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

    func insertTextAttachment(
        content: String,
        preferredName: String?,
        into target: TemporaryStorage? = nil,
        batch: LargeTextImportBatch? = nil,
    ) {
        guard !content.isEmpty else { return }
        let target = target ?? storage
        let fallback = NSLocalizedString("Pasteboard", comment: "") + "-\(UUID().uuidString)"
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let parts = (preferredName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").components(separatedBy: invalid).filter { !$0.isEmpty }
        let baseName = parts.isEmpty ? fallback : parts.joined(separator: "-")
        let fileName = baseName.lowercased().hasSuffix(".txt") ? baseName : "\(baseName).txt"
        do {
            let attachment = try Object.Attachment.makeTextAttachment(text: content, name: fileName, storage: target)
            insert(attachment, into: target)
            if attachment.hasReadableFullTextOriginal {
                if let batch {
                    batch.recordTruncated()
                } else {
                    scheduleLargeTextToolAlertIfNeeded(for: target)
                }
            }
        } catch LargeTextAttachmentProcessor.Error.textTooLong {
            delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
        } catch {
            delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
        }
    }

    func process(image: UIImage) { attachImage { await Object.Attachment.makeImageAttachment(image: image, storage: $0) } }
    func process(imageData data: Data) { attachImage { await Object.Attachment.makeImageAttachment(data: data, storage: $0) } }

    @discardableResult
    func importMessageAttachment(
        _ item: Object.Attachment,
        sourceConversationFileURL: URL? = nil,
        preStagedFileName: String? = nil,
        skipSyncOriginalLookup: Bool = false,
        deferToolAlertTo batch: LargeTextImportBatch? = nil,
    ) -> Object.Attachment? {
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
            if item.isTruncated {
                let stagedName: String?
                if skipSyncOriginalLookup {
                    stagedName = preStagedFileName?.nilIfEmpty
                } else if let preStagedFileName, !preStagedFileName.isEmpty {
                    stagedName = preStagedFileName
                } else {
                    let resolvedOriginalURL: URL? = if let sourceConversationFileURL,
                                                       FileManager.default.fileExists(atPath: sourceConversationFileURL.path)
                    {
                        sourceConversationFileURL
                    } else {
                        LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName)
                    }
                    stagedName = resolvedOriginalURL.flatMap {
                        try? LargeTextAttachmentStaging.stageCopy(of: $0, preferredName: item.name)
                    }
                }
                let preservedConversationFile: String? = stagedName != nil ? item.conversationFile : nil
                let imported = Object.Attachment(
                    type: .text,
                    name: item.name,
                    previewImage: item.previewImage,
                    imageRepresentation: Data(),
                    textRepresentation: item.textRepresentation,
                    storageSuffix: newSuffix,
                    isTruncated: true,
                    totalLines: item.totalLines,
                    totalCharacters: item.totalCharacters,
                    originalByteCount: item.originalByteCount,
                    stagedFileName: stagedName,
                    conversationFile: preservedConversationFile,
                )
                attachmentsBar.insert(item: imported)
                if imported.hasReadableFullTextOriginal {
                    if let batch {
                        batch.recordTruncated()
                    } else {
                        scheduleLargeTextToolAlertIfNeeded(for: storage)
                    }
                }
                return imported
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

    /// `target` is the draft the text was dropped in, the open one if there is none.
    func handleDroppedText(_ text: String, into target: TemporaryStorage? = nil, batch: LargeTextImportBatch? = nil) {
        guard !text.isEmpty else { return }
        let target = target ?? storage
        if isOpen(target) {
            guard delegate?.onRichEditorIsReadOnly() != true, !toolApproval.isPresenting else { return }
        }
        if EditorBehavior.pasteLargeTextContentAsFile, text.count > 512 {
            insertTextAttachment(content: text, preferredName: nil, into: target, batch: batch)
            return
        }
        guard isOpen(target) else {
            changeDraft(of: target) { $0.text += text }
            return
        }
        let existing = inputEditor.textView.text ?? ""
        let updated = existing.isEmpty ? text : existing + text
        inputEditor.set(text: updated)
        handleTextChanged(updated)
    }

    /// Compares ids: each opening of a conversation makes a new `storage`.
    private func isOpen(_ target: TemporaryStorage) -> Bool {
        target.id == storage.id || currentId(of: target) == currentId(of: storage)
    }

    /// A conversation chosen while it downloaded has another id once it arrived.
    private func currentId(of target: TemporaryStorage) -> String {
        ConversationManager.shared.files.arrivedConversationId(for: target.id) ?? target.id
    }

    /// Changes the stored draft of a conversation that is not open. False if the conversation is gone.
    @discardableResult
    private func changeDraft(of target: TemporaryStorage, _ change: (inout Object) -> Void) -> Bool {
        let manager = ConversationManager.shared
        let id = currentId(of: target)
        guard manager.conversation(identifier: id) != nil else { return false }
        var draft = manager.getRichEditorObject(identifier: id) ?? Object()
        change(&draft)
        manager.setRichEditorObject(identifier: id, draft)
        return true
    }

    /// Adds to the draft of the conversation an attachment was chosen in, which may not be the open one any more.
    private func insert(_ attachment: Object.Attachment, into target: TemporaryStorage, replacing photo: LoadingPhoto.ID? = nil) {
        if isOpen(target) {
            attachmentsBar.insert(item: attachment, replacingLoading: photo)
        } else if !changeDraft(of: target, { $0.attachments.append(attachment) }) {
            try? FileManager.default.removeItem(at: target.absoluteURL(attachment.storageSuffix))
            LargeTextAttachmentStaging.remove(fileName: attachment.stagedFileName)
        }
    }

    // MARK: Photos on Their Way

    /// Shows at once that a photo is coming, so a message is not sent without it.
    private func beginLoadingPhoto(into target: TemporaryStorage) -> LoadingPhoto.ID {
        let photo = LoadingPhoto(target: target)
        loadingPhotos.append(photo)
        showLoadingPhotos()
        return photo.id
    }

    func showLoadingPhotos() {
        attachmentsBar.show(loading: loadingPhotos.filter { isOpen($0.target) }.map(\.id))
    }

    func cancelLoadingPhoto(_ id: LoadingPhoto.ID) {
        guard let index = loadingPhotos.firstIndex(where: { $0.id == id }) else { return }
        loadingPhotos.remove(at: index).progress?.cancel()
        showLoadingPhotos()
        reportIfNothingLoads()
    }

    private func reportIfNothingLoads() {
        if attachmentsBar.loadingIDs.isEmpty { onPhotosLoaded?() }
    }

    /// Those of the open conversation.
    func cancelLoadingPhotos() {
        attachmentsBar.loadingIDs.forEach(cancelLoadingPhoto)
    }

    private func finishLoadingPhoto(_ id: LoadingPhoto.ID, _ make: @MainActor (TemporaryStorage) async -> Object.Attachment?) async {
        guard let target = loadingPhotos.first(where: { $0.id == id })?.target else { return }
        let attachment = await make(target)
        guard let index = loadingPhotos.firstIndex(where: { $0.id == id }) else {
            // Removed by the person meanwhile.
            if let attachment { try? FileManager.default.removeItem(at: target.absoluteURL(attachment.storageSuffix)) }
            return
        }
        loadingPhotos.remove(at: index)
        guard let attachment else {
            // Not sent without the photo.
            ShortcutPendingSendCoordinator.shared.consumePendingSend(for: target.id)
            showLoadingPhotos()
            delegate?.onRichEditorError(NSLocalizedString("Failed to process image.", comment: ""))
            reportIfNothingLoads()
            return
        }
        insert(attachment, into: target, replacing: id)
        reportIfNothingLoads()
    }

    /// Loads a photo that was picked or dropped. The app may have to wait for its data, if it is still in iCloud say.
    private func attachPhoto(from provider: NSItemProvider) {
        let id = beginLoadingPhoto(into: storage)
        let progress: Progress = if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                Task { @MainActor [weak self] in
                    await self?.photoArrived(id) { storage in
                        guard let data, !data.isEmpty else { return nil }
                        return await Object.Attachment.makeImageAttachment(data: data, storage: storage)
                    }
                }
            }
        } else {
            provider.loadObject(ofClass: UIImage.self) { [weak self] reading, _ in
                let image = reading as? UIImage
                Task { @MainActor [weak self] in
                    await self?.photoArrived(id) { storage in
                        guard let image else { return nil }
                        return await Object.Attachment.makeImageAttachment(image: image, storage: storage)
                    }
                }
            }
        }
        if let index = loadingPhotos.firstIndex(where: { $0.id == id }) { loadingPhotos[index].progress = progress }
    }

    private func photoArrived(_ id: LoadingPhoto.ID, _ make: @escaping @MainActor (TemporaryStorage) async -> Object.Attachment?) async {
        #if DEBUG
            // Keeps the loading cell on screen for a screenshot: launch with `FLOWDOWN_DEBUG_PHOTO_DELAY=30` (seconds).
            if let delay = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_PHOTO_DELAY"].flatMap(Double.init) {
                try? await Task.sleep(for: .seconds(delay))
            }
        #endif
        importQueue.enqueue { [weak self] in await self?.finishLoadingPhoto(id, make) }
    }

    private func attachImage(_ make: @escaping @MainActor (TemporaryStorage) async -> Object.Attachment?) {
        let id = beginLoadingPhoto(into: storage)
        Task { @MainActor [weak self] in await self?.finishLoadingPhoto(id, make) }
    }

    // MARK: Files

    func process(file: URL) {
        let fileType = UTType(filenameExtension: file.pathExtension)
        if fileType?.conforms(to: .audio) == true || fileType?.conforms(to: .pdf) == true || file.pathExtension.lowercased() == "pdf" {
            let target = storage
            importQueue.enqueue { [weak self] in
                await self?.processFileSerialized(file, cleanupDir: nil, into: target)
            }
            return
        }
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.isImageData {
            process(imageData: data)
            return
        }
        let target = storage
        importQueue.enqueue { [weak self] in
            await self?.importPlainTextFile(file, into: target)
        }
    }

    /// Loads files that were picked or dropped, one after another, into the conversation they were chosen in.
    private func enqueueFile(_ staged: StagedImport, into target: TemporaryStorage, photo: LoadingPhoto.ID? = nil, batch: LargeTextImportBatch? = nil) {
        importQueue.enqueue { [weak self] in
            await self?.processFileSerialized(staged.fileURL, cleanupDir: staged.cleanupDir, into: target, photo: photo, batch: batch)
        }
    }

    /// `photo` is the cell that stands for the file until it is loaded.
    func processFileSerialized(
        _ file: URL,
        cleanupDir: URL?,
        into target: TemporaryStorage,
        photo: LoadingPhoto.ID? = nil,
        batch: LargeTextImportBatch? = nil,
    ) async {
        defer {
            if let photo, loadingPhotos.contains(where: { $0.id == photo }) {
                ShortcutPendingSendCoordinator.shared.consumePendingSend(for: target.id)
                cancelLoadingPhoto(photo)
            }
            if let cleanupDir {
                try? FileManager.default.removeItem(at: cleanupDir)
            }
        }
        guard !isOpen(target) || delegate?.onRichEditorIsReadOnly() != true else { return }
        if let photo, !loadingPhotos.contains(where: { $0.id == photo }) { return }
        let fileType = UTType(filenameExtension: file.pathExtension)
        if fileType?.conforms(to: .audio) == true {
            await transcodeAndAttachAudioSerialized(file: file, into: target)
            return
        }
        if fileType?.conforms(to: .pdf) != true,
           let data = try? Data(contentsOf: file, options: .mappedIfSafe),
           data.isImageData
        {
            await finishLoadingPhoto(photo ?? beginLoadingPhoto(into: target)) {
                await Object.Attachment.makeImageAttachment(data: data, storage: $0)
            }
            return
        }
        if fileType?.conforms(to: .pdf) == true || file.pathExtension.lowercased() == "pdf" {
            await processPDFSerialized(file: file, into: target, batch: batch)
            return
        }
        await importPlainTextFile(file, into: target, batch: batch)
    }

    private func importPlainTextFile(_ file: URL, into target: TemporaryStorage, batch: LargeTextImportBatch? = nil) async {
        do {
            let attachment = try await Task.detached(priority: .userInitiated) {
                try Object.Attachment.makeTextAttachment(file: file, storage: target)
            }.value
            insert(attachment, into: target)
            if attachment.hasReadableFullTextOriginal {
                if let batch {
                    batch.recordTruncated()
                } else {
                    scheduleLargeTextToolAlertIfNeeded(for: target)
                }
            }
        } catch LargeTextAttachmentProcessor.Error.textTooLong {
            delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
        } catch LargeTextAttachmentProcessor.Error.unreadable {
            delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
        } catch {
            delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
        }
    }

    func presentLargeTextToolAlert(for state: LargeTextAttachmentToolState) async -> LargeTextToolAlertOutcome {
        guard !isPresentingLargeTextToolAlert else {
            return state.enableButtonTitle == nil ? .acknowledged : .sendExcerptOnly
        }
        isPresentingLargeTextToolAlert = true
        defer { isPresentingLargeTextToolAlert = false }
        if let customPresenter = largeTextToolAlertPresenter {
            return await customPresenter(state)
        }
        guard state.needsAlert else { return .acknowledged }
        guard let presenter = parentViewController?.topPresentableController else {
            return state.enableButtonTitle == nil ? .acknowledged : .sendExcerptOnly
        }
        return await withCheckedContinuation { continuation in
            let gate = ResumeGate(continuation)
            let alert = AlertViewController(title: state.title, message: state.message) { context in
                if let enableTitle = state.enableButtonTitle {
                    context.addAction(title: state.secondaryButtonTitle) {
                        context.dispose { gate.resume(.sendExcerptOnly) }
                    }
                    context.addAction(title: enableTitle, attribute: .accent) {
                        context.dispose { gate.resume(.enabledTools) }
                    }
                } else {
                    context.addAction(title: state.secondaryButtonTitle, attribute: .accent) {
                        context.dispose { gate.resume(.acknowledged) }
                    }
                }
            }
            if !presenter.presentOnTop(alert, animated: true) {
                gate.resume(state.enableButtonTitle == nil ? .acknowledged : .sendExcerptOnly)
            }
        }
    }

    func presentLargeTextToolAlertIfNeeded(for batch: LargeTextImportBatch, target: TemporaryStorage) async {
        guard batch.hasTruncatedAttachment, isOpen(target) else { return }
        await presentLargeTextToolAlertIfNeededForCurrentDraft()
    }

    func presentLargeTextToolAlertIfNeededForCurrentDraft() async {
        guard !isPresentingLargeTextToolAlert, !isLargeTextSendPending else { return }
        guard attachmentsBar.attachments.values.contains(where: \.hasReadableFullTextOriginal) else { return }
        let state = currentLargeTextToolState
        guard state.needsAlert else { return }
        let outcome = await presentLargeTextToolAlert(for: state)
        switch outcome {
        case .enabledTools:
            applyLargeTextToolEnablement(for: state)
            lastAlertedLargeTextToolState = nil
        case .sendExcerptOnly, .acknowledged:
            lastAlertedLargeTextToolState = state
        }
    }

    func scheduleLargeTextToolAlertIfNeeded(for target: TemporaryStorage? = nil) {
        let target = target ?? storage
        let batch = LargeTextImportBatch()
        batch.recordTruncated()
        importQueue.enqueue { [weak self] in
            await self?.presentLargeTextToolAlertIfNeeded(for: batch, target: target)
        }
    }

    private func transcodeAndAttachAudioSerialized(file: URL, into target: TemporaryStorage) async {
        guard let presenter = parentViewController?.topPresentableController else {
            do {
                let transcode = try await Task.detached(priority: .userInitiated) {
                    try await AudioTranscoder.transcode(url: file)
                }.value
                let attachment = try await Object.Attachment.makeAudioAttachment(
                    transcoded: transcode,
                    storage: target,
                    suggestedName: file.lastPathComponent,
                )
                insert(attachment, into: target)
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
                            storage: target,
                            suggestedName: file.lastPathComponent,
                        )
                    } catch {
                        caughtError = error
                    }
                    await withCheckedContinuation { (dismissCont: CheckedContinuation<Void, Never>) in
                        alert.dismiss(animated: true) { dismissCont.resume() }
                    }
                    if let attachment, let self {
                        self.insert(attachment, into: target)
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

    private func processPDFSerialized(file: URL, into target: TemporaryStorage, batch: LargeTextImportBatch? = nil) async {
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

        switch choice {
        case .cancel:
            return
        case .importText:
            await importPDFText(pdf.string ?? "", fileName: file.lastPathComponent, into: target, batch: batch)
        case .convertToImages:
            await convertPDFToImagesSerialized(pdf, into: target)
        }
    }

    func importPDFText(
        _ text: String,
        fileName: String,
        into target: TemporaryStorage? = nil,
        batch: LargeTextImportBatch? = nil,
    ) async {
        let target = target ?? storage
        do {
            let attachment = try Object.Attachment.makeTextAttachment(text: text, name: fileName, storage: target)
            insert(attachment, into: target)
            if attachment.hasReadableFullTextOriginal {
                if let batch {
                    batch.recordTruncated()
                } else if isOpen(target) {
                    await presentLargeTextToolAlertIfNeededForCurrentDraft()
                }
            }
        } catch LargeTextAttachmentProcessor.Error.textTooLong {
            delegate?.onRichEditorError(NSLocalizedString("Text too long.", comment: ""))
        } catch {
            delegate?.onRichEditorError(NSLocalizedString("Failed to save text.", comment: ""))
        }
    }

    private func convertPDFToImagesSerialized(_ pdf: PDFDocument, into target: TemporaryStorage) async {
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

        guard !images.isEmpty else {
            await Self.presentAlertAndWait(on: presenter, title: "Error", message: "Failed to convert PDF pages to images.")
            return
        }
        for image in images {
            await finishLoadingPhoto(beginLoadingPhoto(into: target)) {
                await Object.Attachment.makeImageAttachment(image: image, storage: $0)
            }
        }
        guard isOpen(target) else { return }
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

    private func enqueueFolderImports(
        _ result: (staged: [StagedImport], truncated: Bool, empty: Bool),
        into target: TemporaryStorage,
        batch: LargeTextImportBatch? = nil,
    ) {
        if result.empty {
            delegate?.onRichEditorError(String(localized: "No importable files found in folder."))
            return
        }
        result.staged.forEach { enqueueFile($0, into: target, batch: batch) }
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

    @MainActor
    private final class DropBatchTracker {
        let batch = LargeTextImportBatch()
        let target: TemporaryStorage
        private var remainingProviders: Int
        private weak var editor: RichEditorView?

        init(count: Int, target: TemporaryStorage, editor: RichEditorView) {
            remainingProviders = count
            self.target = target
            self.editor = editor
        }

        func providerFinished() {
            remainingProviders -= 1
            guard remainingProviders == 0, let editor else { return }
            let batch = batch
            let target = target
            editor.importQueue.enqueue { [weak editor] in
                await editor?.presentLargeTextToolAlertIfNeeded(for: batch, target: target)
            }
        }
    }

    public func dropInteraction(_: UIDropInteraction, performDrop session: any UIDropSession) {
        clearAllDropHighlights()
        guard delegate?.onRichEditorIsReadOnly() != true, !toolApproval.isPresenting else { return }

        let localAttachments = MenuHost.localDraggedAttachments(in: session)
        if !localAttachments.isEmpty {
            let target = storage
            let hasTruncated = localAttachments.contains { $0.item.type == .text && $0.item.isTruncated }
            if !hasTruncated {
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
            importQueue.enqueue { [weak self] in
                guard let self, self.isOpen(target),
                      self.delegate?.onRichEditorIsReadOnly() != true, !self.toolApproval.isPresenting
                else { return }
                let batch = LargeTextImportBatch()
                var insertedAny = false
                var hasUndownloaded = false
                for dragged in localAttachments {
                    if dragged.item.type == .text, dragged.item.isTruncated {
                        let engine = ConversationSessionManager.shared.cachedSession(for: dragged.conversationID)?.engine
                        let resolution: FDConvSession.ConversationFileResolution = if let engine {
                            await engine.resolveConversationFile(for: dragged.item)
                        } else {
                            .missing
                        }
                        guard self.isOpen(target),
                              self.delegate?.onRichEditorIsReadOnly() != true, !self.toolApproval.isPresenting
                        else { return }
                        switch resolution {
                        case let .available(url):
                            let staged = await Task.detached(priority: .userInitiated) {
                                try? LargeTextAttachmentStaging.stageCopy(of: url, preferredName: dragged.item.name)
                            }.value
                            guard self.isOpen(target),
                                  self.delegate?.onRichEditorIsReadOnly() != true, !self.toolApproval.isPresenting
                            else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                                return
                            }
                            if self.importMessageAttachment(dragged.item, preStagedFileName: staged, skipSyncOriginalLookup: true, deferToolAlertTo: batch) != nil {
                                insertedAny = true
                            } else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                            }
                        case .notDownloaded:
                            hasUndownloaded = true
                        case .missing:
                            let staged = await Task.detached(priority: .userInitiated) { () -> String? in
                                guard let existing = LargeTextAttachmentStaging.existingFileURL(for: dragged.item.stagedFileName) else { return nil }
                                return try? LargeTextAttachmentStaging.stageCopy(of: existing, preferredName: dragged.item.name)
                            }.value
                            guard self.isOpen(target),
                                  self.delegate?.onRichEditorIsReadOnly() != true, !self.toolApproval.isPresenting
                            else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                                return
                            }
                            if self.importMessageAttachment(dragged.item, preStagedFileName: staged, skipSyncOriginalLookup: true, deferToolAlertTo: batch) != nil {
                                insertedAny = true
                            } else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                            }
                        }
                    } else if self.importMessageAttachment(dragged.item, deferToolAlertTo: batch) != nil {
                        insertedAny = true
                    }
                }
                if hasUndownloaded {
                    self.parentViewController?.presentSimpleAlert(
                        title: "Downloading Conversation",
                        message: "This conversation is downloading from iCloud. Please try again shortly.",
                    )
                } else if insertedAny {
                    Indicator.present(title: "Added", preset: .done, referencingView: self)
                }
                if batch.hasTruncatedAttachment {
                    await self.presentLargeTextToolAlertIfNeeded(for: batch, target: target)
                }
            }
            return
        }

        // The data arrives later, perhaps with another conversation open by then.
        let providers = session.items.map(\.itemProvider)
        guard !providers.isEmpty else { return }
        let target = storage
        let tracker = DropBatchTracker(count: providers.count, target: target, editor: self)
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.folder.identifier) {
                provider.loadFileRepresentation(forTypeIdentifier: UTType.folder.identifier) { [weak self] url, _ in
                    let result = url.map(Self.stageFolderImports(from:))
                    Task { @MainActor [weak self] in
                        defer { tracker.providerFinished() }
                        guard let result else { return }
                        guard let self else {
                            result.staged.forEach { try? FileManager.default.removeItem(at: $0.cleanupDir) }
                            return
                        }
                        enqueueFolderImports(result, into: target, batch: tracker.batch)
                    }
                }
            } else if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                      !provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                      provider.canLoadObject(ofClass: NSString.self) || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            {
                if provider.canLoadObject(ofClass: NSString.self) {
                    _ = provider.loadObject(ofClass: NSString.self) { [weak self] reading, _ in
                        let text = reading as? String
                        Task { @MainActor [weak self] in
                            defer { tracker.providerFinished() }
                            guard let text else { return }
                            self?.importQueue.enqueue { [weak self] in
                                self?.handleDroppedText(text, into: target, batch: tracker.batch)
                            }
                        }
                    }
                } else {
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.plainText.identifier) { [weak self] data, _ in
                        let text = data.flatMap { String(data: $0, encoding: .utf8) }
                        Task { @MainActor [weak self] in
                            defer { tracker.providerFinished() }
                            guard let text else { return }
                            self?.importQueue.enqueue { [weak self] in
                                self?.handleDroppedText(text, into: target, batch: tracker.batch)
                            }
                        }
                    }
                }
            } else if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                      provider.canLoadObject(ofClass: UIImage.self) || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            {
                attachPhoto(from: provider)
                tracker.providerFinished()
            } else if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
                let photo = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) ? beginLoadingPhoto(into: target) : nil
                provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { [weak self] url, _ in
                    guard let url else {
                        Task { @MainActor [weak self] in
                            if let photo { await self?.finishLoadingPhoto(photo) { _ in nil } }
                            tracker.providerFinished()
                        }
                        return
                    }
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                        let result = Self.stageFolderImports(from: url)
                        Task { @MainActor [weak self] in
                            defer { tracker.providerFinished() }
                            guard let self else {
                                result.staged.forEach { try? FileManager.default.removeItem(at: $0.cleanupDir) }
                                return
                            }
                            if let photo { cancelLoadingPhoto(photo) }
                            enqueueFolderImports(result, into: target, batch: tracker.batch)
                        }
                        return
                    }
                    guard let staged = Self.stageDisposableCopy(of: url) else {
                        Task { @MainActor [weak self] in
                            if let photo { await self?.finishLoadingPhoto(photo) { _ in nil } }
                            tracker.providerFinished()
                        }
                        return
                    }
                    Task { @MainActor [weak self] in
                        defer { tracker.providerFinished() }
                        guard let self else {
                            try? FileManager.default.removeItem(at: staged.cleanupDir)
                            return
                        }
                        enqueueFile(staged, into: target, photo: photo, batch: tracker.batch)
                    }
                }
            } else {
                tracker.providerFinished()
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
        results.map(\.itemProvider).forEach(attachPhoto)
    }
}

extension RichEditorView: UIDocumentPickerDelegate {
    public func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        let target = storage
        let batch = LargeTextImportBatch()
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let staged = Self.stageDisposableCopy(of: url) else {
                delegate?.onRichEditorError(NSLocalizedString("Unsupported format.", comment: ""))
                continue
            }
            let isPhoto = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
            enqueueFile(staged, into: target, photo: isPhoto ? beginLoadingPhoto(into: target) : nil, batch: batch)
        }
        importQueue.enqueue { [weak self] in
            await self?.presentLargeTextToolAlertIfNeeded(for: batch, target: target)
        }
    }
}
