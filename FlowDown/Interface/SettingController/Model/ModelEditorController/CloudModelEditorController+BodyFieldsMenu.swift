import Foundation
import Storage
import UIKit

extension CloudModelEditorController {
    static func isEmptyJsonObject(_ jsonString: String) -> Bool {
        guard let data = jsonString.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return jsonObject.isEmpty
    }

    static func prettyPrintedJson(from raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(jsonObject),
              let formatted = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return String(data: formatted, encoding: .utf8)
    }

    /// Provider routing reads `provider.order`, so the list goes inside `provider` while preserving an existing order.
    static func addProviderOrder(to dictionary: inout [String: Any]) {
        var provider = dictionary["provider"] as? [String: Any] ?? [:]
        if provider["order"] == nil { provider["order"] = [String]() }
        dictionary["provider"] = provider
    }

    func buildExtraBodyEditorMenu(controller: JsonEditorController) -> UIMenu {
        deferredMenu { Self.buildBodyFieldsMenuElements(dictionary: controller.currentDictionary) { controller.updateValue($0) } }
    }

    static func buildBodyFieldsMenuElements(
        dictionary: [String: Any], apply: @escaping (@escaping (inout [String: Any]) -> Void) -> Void,
    ) -> [UIMenuElement] {
        func action(
            _ title: String, subtitle: String? = nil, active: Bool = false,
            attributes: UIMenuElement.Attributes = [], mutate: @escaping (inout [String: Any]) -> Void,
        ) -> UIAction {
            UIAction(title: title, subtitle: subtitle, attributes: attributes, state: active ? .on : .off) { _ in apply(mutate) }
        }

        let activeEffort = BodyFieldsPreset.activeReasoningEffort(in: dictionary)
        let activeBudget = BodyFieldsPreset.activeReasoningBudget(in: dictionary)
        let activeBudgetPreset = BodyFieldsPreset.activeReasoningBudgetPreset(in: dictionary)
        let activeFormat = BodyFieldsPreset.activeReasoningFormat(in: dictionary)

        var reasoningSections: [UIMenuElement] = [
            inlineMenu([
                action(String(localized: "Disable Reasoning"), active: BodyFieldsPreset.isReasoningDisabled(in: dictionary)) { BodyFieldsPreset.toggleDisableReasoning(in: &$0) },
            ]),
            UIMenu(title: String(localized: "Effort"), subtitle: activeEffort?.localizedTitle, options: [.displayInline], children: BodyFieldsPreset.ReasoningEffort.allCases.map { effort in
                action(effort.localizedTitle, active: activeEffort == effort) { BodyFieldsPreset.setReasoningEffort(effort, in: &$0) }
            }),
            UIMenu(title: String(localized: "Budget"), subtitle: activeBudget.map { String(localized: "\($0) Tokens") }, options: [.displayInline], children: BodyFieldsPreset.ReasoningBudget.allCases.map { budget in
                action(budget.localizedTitle, active: activeBudgetPreset == budget) { BodyFieldsPreset.setReasoningBudget(budget, in: &$0) }
            }),
            UIMenu(title: String(localized: "Parameter Format"), subtitle: activeFormat?.rawValue, options: [.displayInline], children: BodyFieldsPreset.ReasoningFormat.allCases.map { format in
                action(format.rawValue, subtitle: format.localizedSubtitle, active: activeFormat == format) { BodyFieldsPreset.setReasoningFormat(format, in: &$0) }
            }),
        ]
        if BodyFieldsPreset.hasAnyReasoningKey(in: dictionary) {
            reasoningSections.append(inlineMenu([
                action(String(localized: "Clear Reasoning"), attributes: [.destructive]) { BodyFieldsPreset.clearReasoning(in: &$0) },
            ]))
        }

        let reasoningMenu = UIMenu(title: String(localized: "Reasoning"), image: UIImage(systemName: "brain.head.profile"), children: reasoningSections)

        let samplingActions: ([BodyFieldsPreset.SamplingParameter]) -> [UIAction] = { params in
            params.map { param in
                action(param.rawValue, active: BodyFieldsPreset.isSamplingParameterActive(param, in: dictionary)) { BodyFieldsPreset.toggleSamplingParameter(param, in: &$0) }
            }
        }
        let samplingMenu = UIMenu(title: String(localized: "Sampling"), image: UIImage(systemName: "slider.horizontal.3"), children: [
            inlineMenu(samplingActions(BodyFieldsPreset.SamplingParameter.coreCases)),
            UIMenu(title: String(localized: "Advanced"), options: [.displayInline], children: samplingActions(BodyFieldsPreset.SamplingParameter.advancedCases)),
        ])

        let providerMenu = UIMenu(title: String(localized: "Provider"), image: UIImage(systemName: "server.rack"), children: BodyFieldsPreset.ProviderOption.allCases.map { option in
            action(option.localizedTitle, active: BodyFieldsPreset.isProviderOptionActive(option, in: dictionary)) { BodyFieldsPreset.toggleProviderOption(option, in: &$0) }
        })

        let modalitiesMenu = UIMenu(title: String(localized: "Modalities"), image: UIImage(systemName: "rectangle.stack"), children: BodyFieldsPreset.ModalityDirection.allCases.map { dir in
            UIMenu(title: dir.localizedTitle, options: [.displayInline], children: BodyFieldsPreset.ModalityValue.allCases.map { mod in
                action(mod.localizedTitle, active: BodyFieldsPreset.isModalityActive(direction: dir, modality: mod, in: dictionary)) {
                    BodyFieldsPreset.toggleModality(direction: dir, modality: mod, in: &$0)
                }
            })
        })

        return [reasoningMenu, samplingMenu, providerMenu, modalitiesMenu]
    }
}
