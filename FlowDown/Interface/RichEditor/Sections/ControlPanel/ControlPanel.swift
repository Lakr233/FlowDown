import Combine
import UIKit

class ControlPanel: EditorSectionView {
    let isPanelOpen = CurrentValueSubject<Bool, Never>(false)
    let buttonHeight: CGFloat = 100
    let buttonSpacing: CGFloat = 10
    private var buttonViews: [PanelButton] = []

    override func initializeViews() {
        super.initializeViews()
        var items: [(String, String, (RichEditorView) -> Void)] = [
            (NSLocalizedString("Photo", comment: ""), "image.up", { $0.openPhotoPicker() }),
            (NSLocalizedString("File", comment: ""), "attachment", { $0.openFilePicker() }),
            (NSLocalizedString("Web", comment: ""), "link", { $0.requestWebScrubber() }),
        ]
        #if !targetEnvironment(macCatalyst)
            items.insert((NSLocalizedString("Camera", comment: ""), "camera", { $0.openCamera() }), at: 0)
        #endif
        buttonViews = items.map { title, icon, handler in
            let button = PanelButton(title: title, icon: icon) { [weak self] in
                if let editor = self?.ancestor(of: RichEditorView.self) { handler(editor) }
            }
            button.alpha = 0
            addSubview(button)
            return button
        }
        isPanelOpen.removeDuplicates().ensureMainThread()
            .sink { [weak self] isOpen in
                guard let self else { return }
                heightPublisher.send(isOpen ? buttonHeight : 0)
                if let editor = ancestor(of: RichEditorView.self) {
                    editor.quickSettingBar.isOpen = !isOpen
                    editor.inputEditor.isControlPanelOpened = isOpen
                }
            }
            .store(in: &cancellables)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let buttonWidth = ceil(bounds.width + buttonSpacing) / CGFloat(buttonViews.count) - buttonSpacing
        for (idx, view) in buttonViews.enumerated() {
            view.frame = CGRect(x: CGFloat(idx) * (buttonWidth + buttonSpacing), y: 0, width: buttonWidth, height: buttonHeight)
            view.alpha = isPanelOpen.value ? 1 : 0
        }
    }

    func toggle() { doWithAnimation { [self] in isPanelOpen.send(!isPanelOpen.value) } }
    func close() { if isPanelOpen.value { toggle() } }
}

private final class PanelButton: UIView {
    private let backgroundView = UIView()
    private let imageView = UIImageView()
    private let labelView = UILabel()
    private let action: () -> Void

    init(title: String, icon: String, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        backgroundView.backgroundColor = .label.withAlphaComponent(0.05)
        backgroundView.layer.cornerRadius = 16
        backgroundView.layer.cornerCurve = .continuous
        addSubview(backgroundView)
        imageView.contentMode = .scaleAspectFit
        imageView.tintColor = .label.withAlphaComponent(0.75)
        imageView.image = UIImage(named: icon)?.withRenderingMode(.alwaysTemplate)
        backgroundView.addSubview(imageView)
        labelView.text = title
        labelView.textAlignment = .center
        labelView.font = .preferredFont(forTextStyle: .footnote)
        labelView.textColor = .secondaryLabel
        addSubview(labelView)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(onTapped)))
        isUserInteractionEnabled = true
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let labelHeight: CGFloat = 32
        backgroundView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - labelHeight)
        imageView.frame = CGRect(x: (backgroundView.bounds.width - 28) / 2, y: (backgroundView.bounds.height - 28) / 2, width: 28, height: 28)
        labelView.frame = CGRect(x: 0, y: backgroundView.frame.maxY, width: bounds.width, height: labelHeight)
    }

    @objc private func onTapped() {
        puddingAnimate()
        action()
    }
}
