import AlertController
import RunestoneEditor
import Storage
import UIKit
import WebKit

extension UIViewController {
    @objc func dismissOrPop() {
        if let nav = navigationController, nav.viewControllers.first !== self { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }

    func presentOKAlert(title: String.LocalizationValue, message: String.LocalizationValue) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) { context.dispose() }
        }
        present(alert, animated: true)
    }
}

class CodeEditorController: UIViewController {
    let textView = RunestoneEditorView.new()
    private var collector: ((String) -> Void)?
    lazy var doneBarButtonItem: UIBarButtonItem = {
        let item = UIBarButtonItem.duoItem(
            title: String(localized: "Done"),
            symbol: "checkmark",
            priority: .high,
        )
        item.style = .done
        item.target = self
        item.action = #selector(done)
        return item
    }()

    lazy var cancelBarButtonItem: UIBarButtonItem = {
        let item = UIBarButtonItem.duoItem(
            title: String(localized: "Cancel"),
            symbol: "xmark",
            priority: .high,
        )
        item.target = self
        item.action = #selector(dismissOrPop)
        return item
    }()

    init(language: String? = nil, text: String) {
        super.init(nibName: nil, bundle: nil)
        textView.clipsToBounds = true
        textView.alwaysBounceVertical = true
        textView.isEditable = true
        textView.text = text
        textView.apply(theme: TomorrowTheme())
        navigationItem.rightBarButtonItems = [doneBarButtonItem]
        let resolved = language.flatMap(TreeSitterLanguage.language(withIdentifier:)) ?? TreeSitterLanguage.language(withIdentifier: "markdown")
        if let resolved { textView.applyAsync(language: resolved, text: text) {} }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
        view.addSubview(textView)
        textView.snp.makeConstraints { $0.edges.equalToSuperview() }
        textView.textContainerInset.bottom = 400
    }

    @objc func done() {
        collector?(textView.text)
        dismissOrPop()
    }

    func collectEditedContent(_ block: @escaping (String) -> Void) {
        assert(collector == nil && textView.isEditable)
        collector = block
        navigationItem.leftBarButtonItems = [cancelBarButtonItem]
    }
}

class JsonEditorController: CodeEditorController, TextViewDelegate {
    var onTextDidChange: ((String) -> Void)?
    private let initialText: String
    private var didCommitEdit = false

    var secondaryMenuBuilder: ((JsonEditorController) -> UIMenu)? {
        didSet {
            navigationItem.rightBarButtonItems = secondaryMenuBuilder.map { builder in
                [
                    doneBarButtonItem,
                    MenuHost.barButtonItem(
                        title: String(localized: "Add"),
                        symbol: "plus",
                        priority: .low,
                        menu: builder(self),
                    ),
                ]
            } ?? [doneBarButtonItem]
        }
    }

    var currentDictionary: [String: Any] { (try? Self.applying({ _ in }, to: textView.text)) ?? [:] }

    init(text: String) {
        initialText = text
        super.init(language: "json", text: text)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        textView.editorDelegate = self
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        let isClosing = isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true
        if isClosing, !didCommitEdit { onTextDidChange?(initialText) }
    }

    func set(dic: [String: Any]) {
        do {
            let data = try JSONSerialization.data(withJSONObject: dic, options: [.prettyPrinted, .sortedKeys])
            guard let text = String(data: data, encoding: .utf8) else { throw NSError() }
            textView.text = text
            onTextDidChange?(textView.text)
        } catch {
            presentOKAlert(title: "Error", message: .init(error.localizedDescription))
        }
    }

    override func done() {
        if textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            textView.text = "{}"
            onTextDidChange?(textView.text)
        } else {
            guard parseObject() != nil else { return }
            Logger.ui.infoFile("JsonEditorController done with valid JSON object")
        }
        didCommitEdit = true
        super.done()
    }

    func updateValue(_ callback: (_ temporaryDictionary: inout [String: Any]) -> Void) {
        if let dict = parseObject(callback) { set(dic: dict) }
    }

    private func parseObject(_ callback: (_ temporaryDictionary: inout [String: Any]) -> Void = { _ in }) -> [String: Any]? {
        do {
            return try Self.applying(callback, to: textView.text)
        } catch {
            presentOKAlert(title: "Error", message: .init(String(localized: "Unable to parse JSON: \(error.localizedDescription)")))
            return nil
        }
    }

    static func applying(_ callback: (_ temporaryDictionary: inout [String: Any]) -> Void, to text: String) throws -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var dict: [String: Any] = [:]
        if !trimmed.isEmpty {
            guard let object = try JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
                throw NSError(
                    domain: "JSONValidation", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: String(localized: "JSON must be an object (dictionary), not an array or primitive.")],
                )
            }
            dict = object
        }
        callback(&dict)
        return dict
    }

    func textViewDidChange(_ textView: TextView) { onTextDidChange?(textView.text) }
}

class JsonStringMapEditorController: CodeEditorController {
    init(text: String) { super.init(language: "json", text: text) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func done() {
        if textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            textView.text = "{}"
            super.done()
            return
        }
        guard let data = textView.text.data(using: .utf8) else {
            presentOKAlert(title: "Error", message: "Unable to decode text into data.")
            return
        }
        do {
            let object = try JSONDecoder().decode([String: String].self, from: data)
            Logger.ui.infoFile("JsonStringMapEditorController done with \(object.count) entries")
        } catch {
            presentOKAlert(title: "Error", message: "Unable to decode string key value map from text: \(error.localizedDescription)")
            return
        }
        super.done()
    }
}

class HTMLPreviewController: UIViewController {
    private let content: String
    private let file: (data: Data, name: String, pathExtension: String)?
    /// The page's own origin, at an address that leads nowhere: without one `localStorage` throws, which stops many games. Not
    /// https, which would let the page ask for the camera and more.
    private static let address = URL(string: "http://page.invalid/")!
    let indicator = UIActivityIndicatorView(style: .medium)
    var webView: WKWebView?
    /// Whether the next load of the page's address is the one of its text.
    private var isLoadingText = false

    /// `file` is the file the page comes from, which the page is then named after and can be shared as.
    init(content: String, file: (data: Data, name: String, pathExtension: String)? = nil) {
        self.content = content
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = file?.name ?? String(localized: "Preview")
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
        view.addSubview(indicator)
        indicator.snp.makeConstraints { $0.center.equalToSuperview() }
        indicator.startAnimating()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        view.addSubview(webView)
        // Below the bar, which is clear: the title could not be read on a dark page.
        webView.snp.makeConstraints {
            $0.top.equalTo(view.safeAreaLayoutGuide)
            $0.left.right.bottom.equalToSuperview()
        }
        webView.navigationDelegate = self
        webView.alpha = 0
        self.webView = webView
        loadText(at: Self.address)
        let doneItem = UIBarButtonItem.duoItem(
            title: String(localized: "Done"),
            symbol: "checkmark",
            priority: .high,
        )
        doneItem.style = .done
        doneItem.target = self
        doneItem.action = #selector(dismissOrPop)
        navigationItem.rightBarButtonItems = [doneItem]
        if file != nil {
            navigationItem.leftBarButtonItem = UIBarButtonItem.duoItem(
                title: String(localized: "Share"),
                symbol: "square.and.arrow.up",
                priority: .high,
                primaryAction: UIAction { [weak self] _ in self?.shareFile() },
            )
        }
    }

    private func loadText(at address: URL) {
        isLoadingText = true
        webView?.loadHTMLString(content, baseURL: address)
    }

    private func shareFile() {
        guard let file, let item = navigationItem.leftBarButtonItem else { return }
        DisposableExporter.make(files: [file], title: "Share")?.run(anchor: item, presenter: self, mode: .text)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIView.animate(withDuration: 0.3) {
            self.webView?.alpha = 1
            self.indicator.alpha = 0
        } completion: { _ in self.indicator.removeFromSuperview() }
    }
}

extension HTMLPreviewController: WKNavigationDelegate {
    /// Keeps the page on screen: there is nothing at its address to load, and no way back from a website.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, action.targetFrame?.isMainFrame != false else { return .allow }
        guard url.absoluteString.hasPrefix(Self.address.absoluteString) else {
            if url.isWebLink { MarkdownLinkTapHandler.handle(.url(url), from: webView) }
            return .cancel
        }
        if isLoadingText {
            isLoadingText = false
            return .allow
        }
        let page = url.absoluteString.prefix { $0 != "#" }
        let isShown = page == webView.url?.absoluteString.prefix { $0 != "#" }
        // A link to a part of the page.
        if isShown, url.fragment != nil, action.navigationType != .reload { return .allow }
        // "Play again" reloads the page. Without the part, to which the web view would only scroll.
        if isShown || url.path == "/", let address = URL(string: String(page)) { loadText(at: address) }
        return .cancel
    }
}

#if targetEnvironment(macCatalyst)
    typealias ContentHolderController = AlertBaseController
#else
    typealias ContentHolderController = FadeBarNavigationController
#endif

class TextEditorController: ContentHolderController {
    let rootController = TextEditorContentController()

    init(text: String, readOnly: Bool = false, title: String? = nil, onSave: ((String) -> Void)? = nil) {
        #if targetEnvironment(macCatalyst)
            super.init(rootViewController: UINavigationController(rootViewController: rootController), preferredWidth: 555, preferredHeight: 555)
        #else
            super.init(rootViewController: rootController)
            modalTransitionStyle = .coverVertical
            modalPresentationStyle = .formSheet
            pinnedPreferredContentSize = CGSize(width: 555, height: 555)
            isModalInPresentation = true
        #endif
        rootController.text = text
        if let onSave { rootController.callback = onSave }
        if readOnly {
            rootController.title = title ?? String(localized: "Text Viewer")
            // Nothing typed here would be kept.
            rootController.textView.isEditable = false
            #if targetEnvironment(macCatalyst)
                shouldDismissWhenTappedAround = true
                shouldDismissWhenEscapeKeyPressed = true
            #endif
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    #if !targetEnvironment(macCatalyst)
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .white
        }
    #endif
}

class TextEditorContentController: UIViewController {
    var text = ""
    var callback: (String) -> Void = { _ in }
    let textView = UITextView()

    init() {
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Text Editor")
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
        textView.showsHorizontalScrollIndicator = false
        textView.textColor = .label
        textView.backgroundColor = .clear
        textView.textContainerInset = .init(inset: 10)
        textView.textContainer.lineBreakMode = .byTruncatingTail
        textView.textContainer.lineFragmentPadding = .zero
        textView.font = .preferredFont(forTextStyle: .body)
        textView.clipsToBounds = true
        view.addSubview(textView)
        textView.snp.makeConstraints { make in
            make.top.leading.right.equalToSuperview()
            make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
        }
        assert(navigationController != nil)
        let doneItem = UIBarButtonItem.duoItem(
            title: String(localized: "Done"),
            symbol: "checkmark",
            priority: .high,
            primaryAction: UIAction { [weak self] _ in self?.done() },
        )
        doneItem.style = .done
        navigationItem.rightBarButtonItem = doneItem
        navigationItem.leftBarButtonItem = UIBarButtonItem.duoItem(
            title: String(localized: "Cancel"),
            symbol: "xmark",
            priority: .high,
            primaryAction: UIAction { [weak self] _ in self?.dismissOrPop() },
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        textView.text = text
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        textView.becomeFirstResponder()
    }

    open func done() {
        callback(textView.text)
        dismissOrPop()
    }
}
