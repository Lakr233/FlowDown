import ChatClientKit
import ConfigurableKit
import Foundation
import SnapKit
import UIKit

final class EvaluationCaseDetailController: StackScrollController {
    private let caseItem: EvaluationManifest.Suite.Case
    private let session: EvaluationSession

    init(caseItem: EvaluationManifest.Suite.Case, session: EvaluationSession) {
        self.caseItem = caseItem
        self.session = session
        super.init(nibName: nil, bundle: nil)
        title = caseItem.title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let menu = EvaluationMenuFactory.makeMenu(session: session, caseItem: caseItem) { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        }
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: String(localized: "Actions"), image: UIImage(systemName: "ellipsis"), menu: menu).with {
            $0.accessibilityLabel = String(localized: "Actions")
        }
    }

    override func setupContentViews() {
        addSection(header: String(localized: "Input Content"), emptyFooter: String(localized: "No content."), views: caseItem.content.map(makeContentCard))
        if let output = caseItem.results.last?.output {
            addSection(header: String(localized: "Model Output"), emptyFooter: String(localized: "No content."), views: output.map(makeContentCard))
        } else {
            addSection(header: String(localized: "Model Output"), emptyFooter: String(localized: "No output available."), views: [])
        }
        addSection(
            header: String(localized: "Verifiers"), emptyFooter: String(localized: "No verifier configured."),
            views: caseItem.verifier.map { makeTextCard(header: String(localized: "Verifier"), icon: "checkmark.seal", body: verifierDescription($0)) },
        )
        if caseItem.results.last?.outcome == .awaitingJudging {
            let buttons = [(String(localized: "Fail"), UIColor.systemRed, EvaluationManifest.Suite.Case.Result.Outcome.fail), (String(localized: "Pass"), .systemGreen, .pass)].map { title, color, outcome in
                var config = UIButton.Configuration.filled()
                config.title = title
                config.baseBackgroundColor = color
                return UIButton(configuration: config).with { $0.addAction(UIAction { [weak self] _ in self?.judge(outcome) }, for: .touchUpInside) }
            }
            let row = UIStackView(arrangedSubviews: buttons).with {
                $0.spacing = 16
                $0.distribution = .fillEqually
            }
            addSection(header: String(localized: "Judgement"), views: [makeCard(wrapping: row, insets: UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16), height: 50)])
            EvaluationUI.addFooter(String(localized: "You can also use the Actions menu to re-run or delete."), to: stackView)
        }
        let outcome = (caseItem.results.last?.outcome ?? .notDetermined).display
        addSection(header: String(localized: "Conclusion"), views: [makeTextCard(header: String(localized: "Conclusion"), icon: outcome.icon, body: String(localized: outcome.titleKey))])
        stackView.addArrangedSubviewWithMargin(UIView())
    }

    private func addSection(header: String, emptyFooter: String? = nil, views: [UIView]) {
        EvaluationUI.addHeader(header, to: stackView)
        guard !views.isEmpty else {
            if let emptyFooter { EvaluationUI.addFooter(emptyFooter, to: stackView) }
            return
        }
        for (index, view) in views.enumerated() {
            stackView.addArrangedSubviewWithMargin(view) { $0 = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16) }
            if index < views.count - 1 { stackView.addArrangedSubview(SeparatorView()) }
        }
        stackView.addArrangedSubview(SeparatorView())
    }

    private func judge(_ outcome: EvaluationManifest.Suite.Case.Result.Outcome) {
        guard caseItem.results.last != nil else { return }
        EvaluationMenuFactory.updateOutcome(session: session, caseItem: caseItem, outcome: outcome)
        navigationController?.popViewController(animated: true)
    }

    private func makeContentCard(_ content: EvaluationManifest.Suite.Case.Content) -> UIView {
        let text = content.textRepresentation ?? ""
        let tool = content.toolRepresentation
        let (typeKey, icon, bodyText, extra): (String.LocalizationValue, String, String, [String]) = switch content.type {
        case .instruct: ("System Instruction", "gearshape.2", text, [])
        case .request: ("User Request", "person.fill.viewframe", text, [])
        case .reply: ("Assistant Reply", "sparkles", text, [])
        case .reasoning: ("Reasoning", "brain.head.profile", text, [])
        case .toolDefinition:
            ("Tool Definition", "hammer.fill", tool?.name ?? String(localized: "Unknown"),
             [tool?.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? tool?.description : nil, formatParameters(tool?.parameters)].compactMap(\.self))
        case .toolRequest:
            ("Tool Call", "phone.arrow.up.right", tool.map { String(localized: "Calling: \($0.name)") } ?? String(localized: "Calling Tool..."),
             [formatParameters(tool?.parameters, fallbackRaw: content.textRepresentation)].compactMap(\.self))
        case .toolResponse:
            ("Tool Output", "phone.arrow.down.left", text, [formatParameters(tool?.parameters)].compactMap(\.self))
        }
        var header = String(localized: typeKey)
        if header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { header = String(localized: "Content") }
        let trimmedBody = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondary = extra.joined(separator: "\n\n")
        return makeTextCard(header: header, icon: icon, body: secondary.isEmpty ? trimmedBody : "\(trimmedBody)\n\n\(secondary)")
    }

    private func formatParameters(_ params: [String: AnyCodingValue]?, fallbackRaw: String? = nil) -> String? {
        let title = String(localized: "Parameters")
        if let params {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(params) { return "\(title)\n\n\(String(decoding: data, as: UTF8.self))" }
            return params.isEmpty ? nil : "\(title)\n\n\(String(describing: params))"
        }
        guard let raw = fallbackRaw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let data = raw.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data),
           JSONSerialization.isValidJSONObject(object),
           let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        { return "\(title)\n\n\(String(decoding: encoded, as: UTF8.self))" }
        return "\(title)\n\n\(raw)"
    }

    private func verifierDescription(_ verifier: EvaluationManifest.Suite.Case.Verifier) -> String {
        switch verifier {
        case .open: String(localized: "Open (Human Eval)")
        case let .match(pattern): String(localized: "Match: '\(pattern)'" as String.LocalizationValue)
        case let .matchCaseInsensitive(pattern): String(localized: "Match (Case Insensitive): '\(pattern)'" as String.LocalizationValue)
        case let .contains(pattern): String(localized: "Contains: '\(pattern)'" as String.LocalizationValue)
        case let .containsCaseInsensitive(pattern): String(localized: "Contains (Case Insensitive): '\(pattern)'" as String.LocalizationValue)
        case let .matchRegularExpression(pattern): String(localized: "Regex: '\(pattern)'" as String.LocalizationValue)
        case let .toolCalled(name): String(localized: "Tool Call") + ": \(name)"
        case let .tool(param, value): String(localized: "Tool Param: \(param) == \(String(describing: value))")
        }
    }

    private func makeCard(wrapping child: UIView, insets: UIEdgeInsets, height: CGFloat? = nil) -> UIView {
        let card = UIView().with {
            $0.backgroundColor = .gray.withAlphaComponent(0.1)
            $0.layer.cornerRadius = 10
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        card.addSubview(child)
        child.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(insets)
            if let height { make.height.equalTo(height) }
        }
        return card
    }

    private func makeTextCard(header: String, icon: String?, body: String) -> UIView {
        let headerFont = UIFont.systemFont(ofSize: 13, weight: .semibold)
        let headerLabel = UILabel().with {
            $0.font = headerFont
            $0.textColor = .secondaryLabel
        }
        if let icon, let image = UIImage(systemName: icon) {
            let attachment = NSTextAttachment().with {
                $0.image = image.withTintColor(.secondaryLabel)
                $0.bounds = CGRect(x: 0, y: -2, width: 14, height: 14)
            }
            headerLabel.attributedText = NSMutableAttributedString(attachment: attachment).with {
                $0.append(NSAttributedString(string: "  \(header)", attributes: [.font: headerFont, .foregroundColor: UIColor.secondaryLabel]))
            }
        } else { headerLabel.text = header }

        let textView = UITextView().with {
            $0.backgroundColor = .clear
            $0.isEditable = false
            $0.isScrollEnabled = false
            $0.textContainerInset = .zero
            $0.textContainer.lineFragmentPadding = 0
            $0.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
            $0.textColor = .label
            $0.text = body
        }
        let stack = UIStackView(arrangedSubviews: [headerLabel, textView]).with {
            $0.axis = .vertical
            $0.spacing = 8
        }
        return makeCard(wrapping: stack, insets: UIEdgeInsets(top: 12, left: 16, bottom: 16, right: 16))
    }
}

@MainActor
enum EvaluationMenuFactory {
    static func makeMenu(session: EvaluationSession, caseItem: EvaluationManifest.Suite.Case, onUpdate: @escaping () -> Void = {}) -> UIMenu {
        func action(_ title: String, _ symbol: String, attributes: UIMenuElement.Attributes = [], body: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), attributes: attributes) { _ in
                body()
                onUpdate()
            }
        }
        let markSuccess = action(String(localized: "Mark as Success"), "checkmark.circle") { updateOutcome(session: session, caseItem: caseItem, outcome: .pass) }
        let markFailure = action(String(localized: "Mark as Failure"), "xmark.circle") { updateOutcome(session: session, caseItem: caseItem, outcome: .fail) }
        let reRun = action(String(localized: "Re-run"), "arrow.clockwise") {
            updateOutcome(session: session, caseItem: caseItem, outcome: .notDetermined, resume: true)
        }
        let delete = action(String(localized: "Delete"), "trash", attributes: .destructive) {
            for suite in session.manifests.flatMap(\.suites) {
                if let index = suite.cases.firstIndex(where: { $0.id == caseItem.id }) {
                    suite.cases.remove(at: index)
                    saveAndNotify(session: session)
                    return
                }
            }
        }
        let markActions: [UIAction] = switch caseItem.results.last?.outcome ?? .notDetermined {
        case .pass: [markFailure]
        case .fail: [markSuccess]
        case .notDetermined, .processing, .awaitingJudging: [markSuccess, markFailure]
        }
        return UIMenu(title: "", children: markActions + [reRun, delete])
    }

    static func updateOutcome(session: EvaluationSession, caseItem: EvaluationManifest.Suite.Case, outcome: EvaluationManifest.Suite.Case.Result.Outcome, resume: Bool = false) {
        if let last = caseItem.results.last { last.outcome = outcome } else { caseItem.results.append(.init(outcome: outcome)) }
        if resume { session.resume() }
        saveAndNotify(session: session)
    }

    private static func saveAndNotify(session: EvaluationSession) {
        _ = try? EvaluationSessionManager.shared.save(session)
        NotificationCenter.default.post(name: .evaluationSessionDidUpdate, object: session)
    }
}
