import ChatClientKit
import ConfigurableKit
import UIKit

extension SettingController.SettingContent {
    class InferenceController: SettingPageController {
        init() { super.init(title: "Inference") }

        private let appleIntelligenceToggle = makeAIToggle(key: ModelManager.appleIntelligenceEnabledKey, icon: "apple.intelligence", title: AppleIntelligenceModelNames.local)
        private let privateCloudComputeToggle = makeAIToggle(key: ModelManager.privateCloudComputeEnabledKey, icon: "icloud", title: AppleIntelligenceModelNames.privateCloudCompute)

        private static func makeAIToggle(key: String, icon: String, title: String) -> ConfigurableBooleanBlockView {
            ConfigurableBooleanBlockView(storage: .init(key: key, defaultValue: true, storage: UserDefaultKeyValueStorage(suite: .standard))).with {
                $0.configure(icon: UIImage(systemName: icon))
                $0.configure(title: title)
            }
        }

        override func setupContentViews() {
            super.setupContentViews()
            defer { updateDefaultModelinfoFile() }

            addHeader("Conversation")
            addRow(ConfigurableObject(
                icon: "character.bubble", title: "Chat Template",
                explain: "The template used for new conversations. You can customize the system prompt and other parameters here. Also known as assistant.",
                ephemeralAnnotation: .page { ChatTemplateListController() },
            ).createView())

            addHeader("Parameters")
            addRows([ModelManager.defaultPromptConfigurableObject, ModelManager.extraPromptConfigurableObject, ModelManager.includeDynamicSystemInfo])
            addFooter("The above parameters will be applied to all conversations.")

            if #available(iOS 26.0, macCatalyst 26.0, *) {
                addHeader("Apple Intelligence Models")
                addRow(appleIntelligenceToggle)
                addRow(privateCloudComputeToggle)
                addFooter(.init(AppleIntelligenceModelDescriptions.sectionFooter(isEntitled: PrivateCloudComputeCenter.shared.isEntitled)))
                updateAppleIntelligenceModels()
                appleIntelligenceToggle.onUpdated = { [weak self] isOn in
                    ModelManager.shared.appleIntelligenceEnabled = isOn
                    self?.updateDefaultModelinfoFile()
                }
                privateCloudComputeToggle.onUpdated = { [weak self] isOn in
                    ModelManager.shared.privateCloudComputeEnabled = isOn
                    self?.updateDefaultModelinfoFile()
                }
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            updateDefaultModelinfoFile()
            updateAppleIntelligenceModels()
        }

        func updateAppleIntelligenceModels() {
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                let localReason = PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable ? nil : AppleIntelligenceModel.shared.availabilityDescription.map { String(localized: $0) }
                appleIntelligenceToggle.configure(description: .init(AppleIntelligenceModelDescriptions.text(description: AppleIntelligenceModelDescriptions.local, unavailableReason: localReason)))
            }
            privateCloudComputeToggle.configure(description: .init(AppleIntelligenceModelDescriptions.text(
                description: AppleIntelligenceModelDescriptions.privateCloudCompute, unavailableReason: PrivateCloudComputeCenter.shared.switchReasonText,
            )))
            // Without the entitlement (Developer ID Mac builds) keep the switch off and disabled without altering stored preference.
            let isEntitled = PrivateCloudComputeCenter.shared.isEntitled
            privateCloudComputeToggle.switchView.isEnabled = isEntitled
            if !isEntitled { privateCloudComputeToggle.switchView.setOn(false, animated: false) }
        }

        func updateDefaultModelinfoFile() { ModelManager.shared.checkDefaultModels() }
    }
}

private final class ConfigurableBooleanBlockView: ConfigurableToggleView {
    var onUpdated: ((Bool) -> Void)?
    override func valueChanged() {
        super.valueChanged()
        onUpdated?(boolValue)
    }
}
