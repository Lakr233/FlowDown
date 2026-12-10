import AlertController
import ConfigurableKit
import SnapKit
import UIKit
import UniformTypeIdentifiers

class EvaluationController: FadeBarNavigationController {
    init(identifier: ModelManager.ModelIdentifier) {
        super.init(rootViewController: EvaluationContentController(identifier: identifier))
        modalTransitionStyle = .coverVertical
        modalPresentationStyle = .formSheet
        preferredContentSize = CGSize(width: 600, height: 600)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
    }

    static func begin(controller: UIViewController?, model: ModelManager.ModelIdentifier?) {
        guard let controller, let model else { return }
        controller.present(EvaluationController(identifier: model), animated: true)
    }
}

private final class EvaluationContentController: UIViewController {
    private let identifier: ModelManager.ModelIdentifier
    private var isAlreadyPresented = false

    init(identifier: ModelManager.ModelIdentifier) {
        self.identifier = identifier
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let indicator = UIActivityIndicatorView().with { $0.startAnimating() }
        view.addSubview(indicator)
        indicator.snp.makeConstraints { $0.center.equalToSuperview() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let nav = navigationController, nav.viewControllers.count <= 1 else {
            if navigationController == nil { dismiss(animated: true) }
            assertionFailure()
            return
        }
        if isAlreadyPresented {
            dismiss(animated: true)
        } else {
            nav.pushViewController(EvaluationAssistantController(identifier: identifier), animated: true)
            isAlreadyPresented = true
        }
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
    static func barButton(symbol: String, title: String, style: UIBarButtonItem.Style = .plain, tintColor: UIColor? = nil, target: AnyObject?, action: Selector) -> UIBarButtonItem {
        UIBarButtonItem(image: UIImage(systemName: symbol), style: style, target: target, action: action).with {
            $0.title = title
            $0.accessibilityLabel = title
            if let tintColor { $0.tintColor = tintColor }
        }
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
