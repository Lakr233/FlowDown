import Foundation
import Storage
import UIKit

extension CloudModelEditorController {
    static func isEmptyJsonObject(_ jsonString: String) -> Bool {
        guard
            let data = jsonString.data(using: .utf8),
            let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return jsonObject.isEmpty
    }

    static func prettyPrintedJson(from raw: String) -> String? {
        guard
            let data = raw.data(using: .utf8),
            let jsonObject = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        guard JSONSerialization.isValidJSONObject(jsonObject),
              let formattedData = try? JSONSerialization.data(
                  withJSONObject: jsonObject,
                  options: [.prettyPrinted, .sortedKeys],
              ) else { return nil }
        return String(data: formattedData, encoding: .utf8)
    }

    /// Provider routing reads `provider.order`, so the list goes inside `provider`.
    /// An existing order is kept as is.
    static func addProviderOrder(to dictionary: inout [String: Any]) {
        var provider = dictionary["provider"] as? [String: Any] ?? [:]
        if provider["order"] == nil { provider["order"] = [String]() }
        dictionary["provider"] = provider
    }
}

extension CloudModelEditorController {
    func buildExtraBodyEditorMenu(controller: JsonEditorController) -> UIMenu {
        .init(children: [UIDeferredMenuElement.uncached { comp in
            comp(Self.buildBodyFieldsMenuElements(
                dictionary: controller.currentDictionary,
                apply: { update in
                    controller.updateValue(update)
                },
            ))
        }])
    }

    static func buildBodyFieldsMenuElements(
        dictionary: [String: Any],
        apply: @escaping (@escaping (inout [String: Any]) -> Void) -> Void,
    ) -> [UIMenuElement] {
        [
            buildReasoningMenu(dictionary: dictionary, apply: apply),
            buildSamplingMenu(dictionary: dictionary, apply: apply),
            buildProviderMenu(dictionary: dictionary, apply: apply),
            buildModalitiesMenu(dictionary: dictionary, apply: apply),
        ]
    }

    private static func buildReasoningMenu(
        dictionary: [String: Any],
        apply: @escaping (@escaping (inout [String: Any]) -> Void) -> Void,
    ) -> UIMenu {
        let isDisabled = BodyFieldsPreset.isReasoningDisabled(in: dictionary)
        let hasReasoning = BodyFieldsPreset.hasAnyReasoningKey(in: dictionary)
        let activeEffort = BodyFieldsPreset.activeReasoningEffort(in: dictionary)
        let activeBudget = BodyFieldsPreset.activeReasoningBudget(in: dictionary)
        let activeBudgetPreset = BodyFieldsPreset.activeReasoningBudgetPreset(in: dictionary)
        let activeFormat = BodyFieldsPreset.activeReasoningFormat(in: dictionary)

        var offAndClearActions: [UIMenuElement] = [
            UIAction(
                title: String(localized: "Disable Reasoning"),
                state: isDisabled ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.toggleDisableReasoning(in: &$0) }
            },
        ]

        if hasReasoning {
            offAndClearActions.append(
                UIAction(
                    title: String(localized: "Clear Reasoning"),
                    attributes: [.destructive],
                ) { _ in
                    apply { BodyFieldsPreset.clearReasoning(in: &$0) }
                },
            )
        }

        let offAndClearSection = UIMenu(
            options: [.displayInline],
            children: offAndClearActions,
        )

        let effortActions = BodyFieldsPreset.ReasoningEffort.allCases.map { effort in
            UIAction(
                title: effort.localizedTitle,
                state: activeEffort == effort ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.setReasoningEffort(effort, in: &$0) }
            }
        }

        let effortMenu = UIMenu(
            title: String(localized: "Effort"),
            subtitle: activeEffort?.localizedTitle,
            children: effortActions,
        )

        let budgetActions = BodyFieldsPreset.ReasoningBudget.allCases.map { budget in
            UIAction(
                title: budget.localizedTitle,
                state: activeBudgetPreset == budget ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.setReasoningBudget(budget, in: &$0) }
            }
        }

        let budgetSubtitle = activeBudget.map { String(localized: "\($0) Tokens") }
        let budgetMenu = UIMenu(
            title: String(localized: "Budget"),
            subtitle: budgetSubtitle,
            children: budgetActions,
        )

        let effortAndBudgetSection = UIMenu(
            options: [.displayInline],
            children: [effortMenu, budgetMenu],
        )

        let formatActions = BodyFieldsPreset.ReasoningFormat.allCases.map { format in
            UIAction(
                title: format.rawValue,
                subtitle: format.localizedSubtitle,
                state: activeFormat == format ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.setReasoningFormat(format, in: &$0) }
            }
        }

        let formatMenu = UIMenu(
            title: String(localized: "Parameter Format"),
            subtitle: activeFormat?.rawValue,
            children: formatActions,
        )

        let formatSection = UIMenu(
            options: [.displayInline],
            children: [formatMenu],
        )

        return UIMenu(
            title: String(localized: "Reasoning"),
            image: UIImage(systemName: "brain.head.profile"),
            children: [offAndClearSection, effortAndBudgetSection, formatSection],
        )
    }

    private static func buildSamplingMenu(
        dictionary: [String: Any],
        apply: @escaping (@escaping (inout [String: Any]) -> Void) -> Void,
    ) -> UIMenu {
        let coreActions = BodyFieldsPreset.SamplingParameter.coreCases.map { parameter in
            UIAction(
                title: parameter.rawValue,
                state: BodyFieldsPreset.isSamplingParameterActive(parameter, in: dictionary) ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.toggleSamplingParameter(parameter, in: &$0) }
            }
        }

        let coreSection = UIMenu(
            options: [.displayInline],
            children: coreActions,
        )

        let advancedActions = BodyFieldsPreset.SamplingParameter.advancedCases.map { parameter in
            UIAction(
                title: parameter.rawValue,
                state: BodyFieldsPreset.isSamplingParameterActive(parameter, in: dictionary) ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.toggleSamplingParameter(parameter, in: &$0) }
            }
        }

        let advancedMenu = UIMenu(
            title: String(localized: "Advanced"),
            children: advancedActions,
        )

        return UIMenu(
            title: String(localized: "Sampling"),
            image: UIImage(systemName: "slider.horizontal.3"),
            children: [coreSection, advancedMenu],
        )
    }

    private static func buildProviderMenu(
        dictionary: [String: Any],
        apply: @escaping (@escaping (inout [String: Any]) -> Void) -> Void,
    ) -> UIMenu {
        let actions = BodyFieldsPreset.ProviderOption.allCases.map { option in
            UIAction(
                title: option.localizedTitle,
                state: BodyFieldsPreset.isProviderOptionActive(option, in: dictionary) ? .on : .off,
            ) { _ in
                apply { BodyFieldsPreset.toggleProviderOption(option, in: &$0) }
            }
        }

        return UIMenu(
            title: String(localized: "Provider"),
            image: UIImage(systemName: "server.rack"),
            children: actions,
        )
    }

    private static func buildModalitiesMenu(
        dictionary: [String: Any],
        apply: @escaping (@escaping (inout [String: Any]) -> Void) -> Void,
    ) -> UIMenu {
        let sections = BodyFieldsPreset.ModalityDirection.allCases.map { direction in
            let actions = BodyFieldsPreset.ModalityValue.allCases.map { modality in
                UIAction(
                    title: modality.localizedTitle,
                    state: BodyFieldsPreset.isModalityActive(
                        direction: direction,
                        modality: modality,
                        in: dictionary,
                    ) ? .on : .off,
                ) { _ in
                    apply {
                        BodyFieldsPreset.toggleModality(
                            direction: direction,
                            modality: modality,
                            in: &$0,
                        )
                    }
                }
            }

            return UIMenu(
                title: direction.localizedTitle,
                options: [.displayInline],
                children: actions,
            )
        }

        return UIMenu(
            title: String(localized: "Modalities"),
            image: UIImage(systemName: "rectangle.stack"),
            children: sections,
        )
    }
}
