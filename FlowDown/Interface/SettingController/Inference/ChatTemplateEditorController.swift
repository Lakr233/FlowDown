import Combine
import ConfigurableKit
import UIKit

class ChatTemplateEditorController: SettingPageController, UITextViewDelegate {
    let templateIdentifier: ChatTemplate.ID
    private var template: ChatTemplate
    var cancellables: Set<AnyCancellable> = []

    init(templateIdentifier: ChatTemplate.ID) {
        self.templateIdentifier = templateIdentifier
        guard let template = ChatTemplateManager.shared.template(for: templateIdentifier) else { fatalError("template not found") }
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
        let doneItem = UIBarButtonItem(image: UIImage(systemName: "checkmark"), style: .done, target: self, action: #selector(checkTapped))
        doneItem.title = String(localized: "Done")
        // Trailing, so the leading top of the bar stays free for a vertical bar.
        let rewriteItem = UIBarButtonItem(image: UIImage(systemName: "sparkles"), style: .plain, target: self, action: #selector(sparklesTapped))
        rewriteItem.title = String(localized: "Rewrite")
        navigationItem.rightBarButtonItems = [doneItem, rewriteItem]
        // Edits are saved only by Done; Back would leave without saving them.
        navigationItem.hidesBackButton = true
        observePopWhenRemoved(ChatTemplateManager.shared.$templates, contains: { [templateIdentifier] in $0[templateIdentifier] != nil }, storeIn: &cancellables)
    }

    @objc func checkTapped() {
        ChatTemplateManager.shared.update(template)
        navigationController?.popViewController(animated: true)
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
        presentDeleteConfirmation(title: "Delete Template", message: "Are you sure you want to delete this template? This action cannot be undone.") { [weak self] in
            if let self { ChatTemplateManager.shared.remove(for: templateIdentifier) }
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
        addInfoRow(
            icon: "gear", title: "Application Prompt Behavior",
            description: "Regarding whether the prompt from the application should be inherited or ignored when creating a new conversation from this template.",
            value: behaviorTitle(template.inheritApplicationPrompt),
            menu: { [weak self] view in
                [(true, "arrow.down.circle"), (false, "xmark.circle")].map { inherit, icon in
                    UIAction(title: behaviorTitle(inherit), image: UIImage(systemName: icon)) { [weak self] _ in
                        guard let self else { return }
                        template = template.with { $0.inheritApplicationPrompt = inherit }
                        view.configure(value: behaviorTitle(inherit))
                    }
                }
            },
        )

        addHeader("Management")
        addActionRow(icon: "doc.on.doc", title: "Create Copy", description: "Create a duplicate of this template for further editing.") { [weak self] _ in
            guard let self else { return }
            var newTemplate = template
            newTemplate.id = UUID()
            newTemplate.name = template.name + " " + String(localized: "Copy")
            ChatTemplateManager.shared.addTemplate(newTemplate)
            navigationController?.pushViewController(ChatTemplateEditorController(templateIdentifier: newTemplate.id), animated: true)
        }
        addActionRow(icon: "square.and.arrow.up", title: "Export Template", description: "Export this chat template as a .fdtemplate file for sharing or backup.") { [weak self] controller in
            guard let self, let data = try? ChatTemplateManager.shared.exportTemplateData(template) else { return }
            DisposableExporter(data: data, name: "Export-\(template.name.sanitizedFileName)", pathExtension: "fdtemplate", title: "Export Template").run(anchor: controller.view)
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
