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

/// Runestone's default colors without the strip behind the line numbers, which is pure black in the dark.
private final class CodeEditorTheme: Theme {
    private let base = DefaultTheme()

    let gutterBackgroundColor = UIColor.clear
    let gutterHairlineColor = UIColor.clear
    let selectedLinesGutterBackgroundColor = UIColor.clear

    var font: UIFont { base.font }
    var textColor: UIColor { base.textColor }
    var lineNumberColor: UIColor { base.lineNumberColor }
    var lineNumberFont: UIFont { base.lineNumberFont }
    var selectedLineBackgroundColor: UIColor { base.selectedLineBackgroundColor }
    var selectedLinesLineNumberColor: UIColor { base.selectedLinesLineNumberColor }
    var invisibleCharactersColor: UIColor { base.invisibleCharactersColor }
    var pageGuideHairlineColor: UIColor { base.pageGuideHairlineColor }
    var pageGuideBackgroundColor: UIColor { base.pageGuideBackgroundColor }
    var markedTextBackgroundColor: UIColor { base.markedTextBackgroundColor }

    func textColor(for highlightName: String) -> UIColor? { base.textColor(for: highlightName) }
    func fontTraits(for highlightName: String) -> FontTraits { base.fontTraits(for: highlightName) }
    func highlightedRange(forFoundTextRange range: NSRange, ofStyle style: UITextSearchFoundTextStyle) -> HighlightedRange? {
        base.highlightedRange(forFoundTextRange: range, ofStyle: style)
    }
}

class CodeEditorController: UIViewController {
    let textView = RunestoneEditorView.new()
    private var collector: ((String) -> Void)?
    lazy var doneBarButtonItem = UIBarButtonItem.duoDoneItem(target: self, action: #selector(done))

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
        textView.apply(theme: CodeEditorTheme())
        navigationItem.rightBarButtonItems = [doneBarButtonItem]
        let resolved = language.flatMap(TreeSitterLanguage.language(withIdentifier:)) ?? TreeSitterLanguage.language(withIdentifier: "markdown")
        // Applying a language brings the default theme back.
        if let resolved { textView.applyAsync(language: resolved, text: text) { [textView] in textView.theme = CodeEditorTheme() } }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
        view.addSubview(textView)
        textView.snp.makeConstraints { $0.edges.equalToSuperview() }
        if textView.isEditable {
            textView.textContainerInset.bottom = 400
        } else {
            textView.textContainerInset.bottom = 32
            textView.verticalOverscrollFactor = 0
        }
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

class JsonStringMapEditorController: CodeEditorController, TextViewDelegate {
    /// Whether somebody typed, even if the text is the same again.
    private(set) var wasEdited = false

    init(text: String) { super.init(language: "json", text: text) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        textView.editorDelegate = self
    }

    func textViewDidChange(_: TextView) { wasEdited = true }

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
    /// A dialog of the page waits until the page is on screen, and gets no answer once it is closed.
    private enum Stage { case waiting, shown, closed }
    private var stage = Stage.waiting
    private var waitingDialog: (() -> Void)?
    private var endDialog: (() -> Void)?
    /// The dialogs that each came right after the answer to the last.
    private var dialogsInRow = 0
    private var lastAnswer = Date.distantPast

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
        webView.uiDelegate = self
        webView.alpha = 0
        self.webView = webView
        loadText(at: Self.address)
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDidDisconnect), name: UIScene.didDisconnectNotification, object: nil)
        navigationItem.rightBarButtonItems = [.duoDoneItem(target: self, action: #selector(dismissOrPop))]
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
        stage = .shown
        waitingDialog?()
        waitingDialog = nil
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stage = .waiting
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        endDialogs()
    }

    /// Closed with its window, the page is not told that it disappeared.
    @objc private func sceneDidDisconnect() {
        guard view.window?.windowScene?.activationState ?? .unattached == .unattached else { return }
        endDialogs()
    }

    private func endDialogs() {
        stage = .closed
        waitingDialog = nil
        endDialog?()
    }
}

/// What a page asks in a dialog. The page stands still until the one reply, and WebKit ends the app when none comes: a
/// dialog that goes without one, or never shows, replies `unanswered`.
@MainActor
private final class PageQuestion<Answer: Sendable> {
    fileprivate var reply: (@MainActor (Answer) -> Void)?
    private let unanswered: Answer

    init(unanswered: Answer, reply: @escaping @MainActor (Answer) -> Void) {
        self.unanswered = unanswered
        self.reply = reply
    }

    func answer(_ answer: Answer) {
        let reply = reply
        self.reply = nil
        reply?(answer)
    }

    func end() { answer(unanswered) }

    deinit {
        guard let reply else { return }
        Task { @MainActor [unanswered] in reply(unanswered) }
    }
}

extension HTMLPreviewController: WKUIDelegate {
    func webView(
        _: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame _: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void,
    ) {
        ask(PageQuestion(unanswered: ()) { completionHandler() }) { title, question in
            AlertViewController(title: "\(title)", message: "\(message)") { context in
                context.allowSimpleDispose()
                context.addAction(title: "OK", attribute: .accent) { context.dispose { question.end() } }
            }
        }
    }

    func webView(
        _: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame _: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void,
    ) {
        ask(PageQuestion(unanswered: false, reply: completionHandler)) { title, question in
            AlertViewController(title: "\(title)", message: "\(message)") { context in
                context.allowSimpleDispose()
                context.addAction(title: "Cancel") { context.dispose { question.end() } }
                context.addAction(title: "OK", attribute: .accent) { context.dispose { question.answer(true) } }
            }
        }
    }

    func webView(
        _: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame _: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void,
    ) {
        ask(PageQuestion(unanswered: nil, reply: completionHandler)) { title, question in
            AlertInputViewController(title: "\(title)", message: "\(prompt)", placeholder: "", text: defaultText ?? "", doneButtonText: "OK") {
                question.answer($0)
            }
        }
    }

    /// Shows a dialog of the page over it, and over nothing else: not while something is open there, nor once it is closed.
    /// After some in a row the person can close the page: one that asks in an endless loop covers its Done.
    private func ask<Answer>(_ question: PageQuestion<Answer>, in dialog: @escaping (String, PageQuestion<Answer>) -> AlertViewController) {
        dialogsInRow = Date().timeIntervalSince(lastAnswer) < 1 ? dialogsInRow + 1 : 1
        let reply = question.reply
        question.reply = { [weak self] in
            self?.lastAnswer = .now
            reply?($0)
        }
        let show = { [weak self] in
            guard let self, presentedViewController == nil else { return }
            endDialog = { [weak question] in question?.end() }
            let next = dialog(title ?? "", question)
            guard dialogsInRow > 5 else { return present(next, animated: true) }
            dialogsInRow = 0
            present(AlertViewController(title: "\(title ?? "")", message: "") { context in
                // The page hears back only when it goes: it would ask again at once.
                context.addAction(title: "Close") { context.dispose { withExtendedLifetime(next) { self.dismissOrPop() } } }
                context.addAction(title: "Continue", attribute: .accent) { context.dispose { self.present(next, animated: true) } }
            }, animated: true)
        }
        switch stage {
        case .waiting: waitingDialog = show
        case .shown: show()
        case .closed: break
        }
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
        navigationItem.rightBarButtonItem = .duoDoneItem(primaryAction: UIAction { [weak self] _ in self?.done() })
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
