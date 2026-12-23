import Combine
import ConfigurableKit
import UIKit

class ChatTemplateEditorController: SettingPageController, UITextViewDelegate {
    let templateIdentifier: ChatTemplate.ID
    /// The template as this page opened it: what differs from it was edited here.
    private let original: ChatTemplate
    var template: ChatTemplate { didSet { updateSheetDismissal() } }
    var hasUnsavedChanges: Bool { template != original }
    var cancellables: Set<AnyCancellable> = []
    weak var applicationPromptBehaviorRow: ConfigurableInfoView?
    lazy var actionsBarItem: UIBarButtonItem = MenuHost.barButtonItem(
        title: String(localized: "More Actions"),
        symbol: "ellipsis",
        priority: .low,
        menu: menuHost.barButtonMenu(
            subject: { [weak self] in self.map { ChatTemplateMenuExecutor.subject(for: $0.template) } },
            facts: { MenuFacts() },
        ),
    )
    lazy var menuHost: MenuHost = MenuHost.makeChatTemplateHost(
        viewController: self,
        screen: .chatTemplateEditorBar,
        barItemProvider: { [weak self] in self?.actionsBarItem },
        templateProvider: { [weak self] _ in self?.template },
        onDidDuplicate: { [weak self] newTemplate in
            self?.navigationController?.pushViewController(ChatTemplateEditorController(templateIdentifier: newTemplate.id), animated: true)
        },
        onDidDelete: { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        },
    )

    init(templateIdentifier: ChatTemplate.ID) {
        self.templateIdentifier = templateIdentifier
        guard let template = ChatTemplateManager.shared.template(for: templateIdentifier) else { fatalError("template not found") }
        original = template
        self.template = template
        super.init(title: "Edit Template")
    }

    lazy var nameView = makeInfoRow(
        icon: "rosette", title: "Name", description: "The display name of this chat template.", value: template.name,
    ) { [weak self] view in
        guard let self else { return }
        view.parentViewController?.presentInputAlert(
            title: "Edit Name", message: "The display name of this chat template.", placeholder: "Enter template name", text: template.name,
        ) { [weak self] output in
            guard let self else { return }
            template = template.with { $0.name = output }
            title = template.name
            view.configure(value: output)
        }
    }

    lazy var textEditor = UITextView().with {
        $0.isSelectable = true
        $0.isEditable = true
        $0.isScrollEnabled = true
        $0.font = .preferredFont(forTextStyle: .body)
        $0.backgroundColor = .secondarySystemBackground
        $0.layer.cornerRadius = 8
        $0.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        $0.contentInset = .zero
        $0.snp.makeConstraints { $0.height.equalTo(200) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let doneItem = UIBarButtonItem.duoItem(title: String(localized: "Done"), symbol: "checkmark", priority: .high)
        doneItem.style = .done
        doneItem.target = self
        doneItem.action = #selector(checkTapped)
        // Trailing, so the leading top of the bar stays free for a vertical bar.
        let rewriteItem = UIBarButtonItem.duoItem(title: String(localized: "Rewrite"), symbol: "sparkles", priority: .standard)
        rewriteItem.target = self
        rewriteItem.action = #selector(sparklesTapped)
        navigationItem.rightBarButtonItems = [doneItem, actionsBarItem, rewriteItem]
        // Edits are saved only by Done; Back would leave without saving them.
        navigationItem.hidesBackButton = true
        observePopWhenRemoved(ChatTemplateManager.shared.$templates, contains: { [templateIdentifier] in $0[templateIdentifier] != nil }, storeIn: &cancellables)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateSheetDismissal()
        #if !targetEnvironment(macCatalyst)
            if let navigationController, navigationController.presentingViewController != nil {
                navigationController.presentationController?.delegate = self
            }
        #endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        updateSheetDismissal(isLeaving: isMovingFromParent)
    }

    /// Unsaved edits keep the sheet from being swiped away, also under a copy opened on top of them.
    private func updateSheetDismissal(isLeaving: Bool = false) {
        guard let navigationController else { return }
        navigationController.isModalInPresentation = navigationController.viewControllers.contains {
            guard let editor = $0 as? ChatTemplateEditorController, !isLeaving || editor !== self else { return false }
            return editor.hasUnsavedChanges
        }
    }

    /// Asks before unsaved edits are given up.
    func confirmDiscardingChanges(onDiscard: @escaping @MainActor () -> Void) {
        guard presentedViewController == nil else { return }
        menuHost.presentConfirmation(
            MenuConfirmation(
                title: String(localized: "Discard Changes?"),
                message: String(localized: "Your changes to this template haven't been saved."),
                confirmTitle: String(localized: "Discard Changes"),
                cancelTitle: String(localized: "Keep Editing"),
            ),
            onConfirm: onDiscard,
        )
    }

    @objc func checkTapped() {
        saveChanges()
        navigationController?.popViewController(animated: true)
    }

    /// Writes only what was edited here: the template may have changed elsewhere since this page opened.
    private func saveChanges() {
        guard hasUnsavedChanges else { return }
        guard let current = ChatTemplateManager.shared.template(for: templateIdentifier) else {
            return ChatTemplateManager.shared.update(template)
        }
        let merged = current.with {
            if template.name != original.name { $0.name = template.name }
            if template.avatar != original.avatar { $0.avatar = template.avatar }
            if template.prompt != original.prompt { $0.prompt = template.prompt }
            if template.inheritApplicationPrompt != original.inheritApplicationPrompt {
                $0.inheritApplicationPrompt = template.inheritApplicationPrompt
            }
        }
        if merged != current { ChatTemplateManager.shared.update(merged) }
    }

    @objc func sparklesTapped() {
        let defaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
        guard !defaultModel.isEmpty else {
            presentSettingAlert(title: "No Model Selected", message: "Please select a model in the input bar first.", confirmAttribute: .normal, allowSimpleDispose: true)
            return
        }
        let modelName = ModelManager.shared.modelName(identifier: defaultModel)
        presentInputAlert(
            title: "Rewrite",
            message: "You can use \(modelName) to rewrite this template, e.g., 'Add more instructions to the template.', or 'Make it more concise.'...",
            placeholder: "Enter instructions...", text: "",
        ) { [self] instructions in
            guard !instructions.isEmpty else { return }
            Indicator.progress(title: "Rewriting Template", controller: self) { completion in
                let result = await withCheckedContinuation { cont in
                    ChatTemplateManager.shared.rewriteTemplate(template: self.template, request: instructions, model: defaultModel) { cont.resume(returning: $0) }
                }
                let newTemplate = try result.get()
                await completion {
                    self.template = newTemplate
                    self.title = newTemplate.name
                    self.nameView.configure(value: newTemplate.name)
                    self.textEditor.text = newTemplate.prompt
                }
            }
        }
    }

    @objc func deleteTapped() {
        let subject = ChatTemplateMenuExecutor.subject(for: template)
        let plan = MenuPlanner.plan(subject: subject, place: menuHost.place, surface: .barButton, facts: MenuFacts())
        if case let .item(deleteItem) = plan.sections.last?.last {
            menuHost.execute(deleteItem, subject: subject)
        }
    }

    func buildApplicationPromptBehaviorActions(updating view: ConfigurableInfoView?) -> [UIAction] {
        let behaviorTitle: (Bool) -> String = { $0 ? String(localized: "Inherit") : String(localized: "Ignore") }
        let currentInherit = template.inheritApplicationPrompt
        return [(true, "arrow.down.circle"), (false, "xmark.circle")].map { inherit, icon in
            UIAction(
                title: behaviorTitle(inherit),
                image: UIImage(systemName: icon),
                state: currentInherit == inherit ? .on : .off,
            ) { [weak self, weak view] _ in
                guard let self else { return }
                template = template.with { $0.inheritApplicationPrompt = inherit }
                view?.configure(value: behaviorTitle(inherit))
            }
        }
    }

    override func setupContentViews() {
        super.setupContentViews()

        let avatarContainer = UIView()
        avatarContainer.snp.makeConstraints { $0.height.equalTo(64) }
        let avatarView = UIImageView(image: UIImage(data: template.avatar) ?? UIImage()).with {
            $0.layer.cornerRadius = 4
            $0.contentMode = .scaleAspectFill
            $0.isUserInteractionEnabled = true
            $0.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(pickAvatarTapped(_:))))
        }
        avatarContainer.addSubview(avatarView)
        avatarView.snp.makeConstraints { make in
            make.width.height.equalTo(64)
            make.center.equalToSuperview()
        }
        addRow(avatarContainer)
        addRow(nameView)

        addHeader("Prompt")
        textEditor.text = template.prompt
        textEditor.delegate = self
        addRow(textEditor) {
            $0.left -= 8
            $0.right -= 8
            $0.top -= 8
            $0.bottom -= 8
        }
        addFooter("The prompt serves as the initial instruction for the language model. It defines the character, behavior, and context for the conversation.")

        addHeader("Configuration")
        let behaviorTitle: (Bool) -> String = { $0 ? String(localized: "Inherit") : String(localized: "Ignore") }
        applicationPromptBehaviorRow = addInfoRow(
            icon: "gear", title: "Application Prompt Behavior",
            description: "Regarding whether the prompt from the application should be inherited or ignored when creating a new conversation from this template.",
            value: behaviorTitle(template.inheritApplicationPrompt),
            menu: { [weak self] view in
                self?.buildApplicationPromptBehaviorActions(updating: view) ?? []
            },
        )

        addHeader("Management")
        addActionRow(icon: "doc.on.doc", title: "Create Copy", description: "Create a duplicate of this template for further editing.") { [weak self] _ in
            guard let self else { return }
            let newTemplate = ChatTemplateMenuExecutor.duplicateTemplate(template)
            navigationController?.pushViewController(ChatTemplateEditorController(templateIdentifier: newTemplate.id), animated: true)
        }
        addActionRow(icon: "square.and.arrow.up", title: "Export Template", description: "Export this chat template as a .fdtemplate file for sharing or backup.") { [weak self] controller in
            guard let self else { return }
            ChatTemplateMenuExecutor.exportTemplate(template, from: controller)
        }
        addActionRow(icon: "trash", title: "Delete Template", description: "Delete this template permanently.", destructive: true) { [weak self] _ in self?.deleteTapped() }

        addIdentifierFooter(image: UIImage(systemName: "text.bubble"), identifier: templateIdentifier.uuidString)
    }

    func textViewDidChange(_ textView: UITextView) { template = template.with { $0.prompt = textView.text } }

    @objc func pickAvatarTapped(_ sender: Any?) {
        guard let view = (sender as? UITapGestureRecognizer)?.view as? UIImageView else {
            assertionFailure()
            return
        }
        let picker = EmojiPickerViewController(sourceView: view) { [weak self] emoji in
            let data = emoji.emoji.textToImage(size: 64)?.pngData() ?? Data()
            if let self { template = template.with { $0.avatar = data } }
            view.image = UIImage(data: data) ?? UIImage()
        }
        view.parentViewController?.present(picker, animated: true)
    }
}

#if !targetEnvironment(macCatalyst)
    extension ChatTemplateEditorController: UIAdaptivePresentationControllerDelegate {
        /// The sheet was swiped, or Escape pressed on a hardware keyboard, with unsaved edits in it.
        func presentationControllerDidAttemptToDismiss(_: UIPresentationController) {
            confirmDiscardingChanges { [weak self] in self?.navigationController?.presentingViewController?.dismiss(animated: true) }
        }
    }
#endif
