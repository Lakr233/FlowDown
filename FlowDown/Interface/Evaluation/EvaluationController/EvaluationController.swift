import AlertController
import ConfigurableKit
import UIKit
import UniformTypeIdentifiers

enum EvaluationController {
    /// Opens the evaluation assistant as the next page of the caller's navigation stack
    /// (the Settings stack for the model list and the model editors), so it enters like
    /// any other second-level page and Back returns to the caller.
    @MainActor
    static func begin(controller: UIViewController?, model: ModelManager.ModelIdentifier?) {
        guard let controller, let model else { return }
        guard let navigationController = controller.navigationController else {
            assertionFailure("the evaluation assistant opens inside the caller's navigation stack")
            return
        }
        navigationController.pushViewController(EvaluationAssistantController(identifier: model), animated: true)
    }
}

extension EvaluationManifest.Suite.Case.Result.Outcome {
    static let displayOrder: [Self] = [.pass, .fail, .processing, .awaitingJudging, .notDetermined]

    var display: (titleKey: String.LocalizationValue, icon: String, color: UIColor) {
        switch self {
        case .pass: ("Passed", "checkmark.seal.fill", .systemGreen)
        case .fail: ("Failed", "xmark.seal.fill", .systemRed)
        case .processing: ("Running", "gearshape.fill", .systemBlue)
        case .awaitingJudging: ("Judging", "eye.fill", .systemOrange)
        case .notDetermined: ("Pending", "circle.dotted", .tertiaryLabel)
        }
    }
}

enum EvaluationUI {
    nonisolated static func makeISO8601JSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    @MainActor
    static func runImport<T>(
        title: String.LocalizationValue, urls: [URL], from controller: UIViewController,
        decode: @escaping (Data) throws -> [T], onFinish: @escaping @MainActor ([T], [Error]) -> Void,
    ) {
        guard !urls.isEmpty else { return }
        Indicator.progress(title: title, controller: controller) { completion in
            var imported: [T] = []
            var failures: [Error] = []
            for url in urls {
                do {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    imported.append(contentsOf: try decode(try Data(contentsOf: url)))
                } catch { failures.append(error) }
            }
            if imported.isEmpty, let first = failures.first { throw first }
            await completion { onFinish(imported, failures) }
        }
    }

    @MainActor
    static func modelTitle(for identifier: ModelManager.ModelIdentifier) -> String {
        ModelManager.shared.localModel(identifier: identifier)?.model_identifier
            ?? ModelManager.shared.cloudModel(identifier: identifier)?.modelFullName
            ?? identifier
    }

    @MainActor
    static func barButton(
        symbol: String,
        title: String,
        style: UIBarButtonItem.Style = .plain,
        tintColor: UIColor? = nil,
        priority: DuoBarPriority = .standard,
        target: AnyObject?,
        action: Selector,
    ) -> UIBarButtonItem {
        let item = UIBarButtonItem.duoItem(
            title: title,
            symbol: symbol,
            accessibilityLabel: title,
            priority: priority,
        )
        item.style = style
        item.target = target
        item.action = action
        if let tintColor { item.tintColor = tintColor }
        return item
    }

    @MainActor
    static func presentDocumentPicker(utTypeIdentifier: String, delegate: UIDocumentPickerDelegate, from controller: UIViewController) {
        // Keep this type strictly conforming to `public.data`.
        controller.present(UIDocumentPickerViewController(forOpeningContentTypes: [UTType(exportedAs: utTypeIdentifier, conformingTo: .data)], asCopy: true).with {
            $0.allowsMultipleSelection = true
            $0.delegate = delegate
        }, animated: true)
    }

    @MainActor
    static func presentOKAlert(title: String.LocalizationValue, message: String.LocalizationValue, from controller: UIViewController) {
        controller.present(AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) { context.dispose() }
        }, animated: true)
    }

    @MainActor
    static func addHeader(_ title: String, to stackView: UIStackView) {
        stackView.addArrangedSubviewWithMargin(ConfigurableSectionHeaderView().with(header: title)) { $0.bottom /= 2 }
        stackView.addArrangedSubview(SeparatorView())
    }

    @MainActor
    static func addFooter(_ footer: String, to stackView: UIStackView) {
        stackView.addArrangedSubviewWithMargin(ConfigurableSectionFooterView().with(footer: footer)) { $0.top /= 2 }
        stackView.addArrangedSubview(SeparatorView())
    }

    @MainActor
    static func addRow(_ view: UIView, to stackView: UIStackView) {
        stackView.addArrangedSubviewWithMargin(view)
        stackView.addArrangedSubview(SeparatorView())
    }
}
