import ConfigurableKit
import MarkdownView
import UIKit

extension SettingController.SettingContent {
    class GeneralController: SettingPageController {
        init() { super.init(title: "General") }

        override func setupContentViews() {
            super.setupContentViews()

            addHeader("Display")
            addRows([
                UIUserInterfaceStyle.configurableObject,
                MessageContentWidth.configurableObject,
                MarkdownTheme.configurableObject,
            ])
            addFooter("The above setting only adjusts the text size in conversations. To change the font size globally, please go to the system settings, as this app follows the system’s font size preferences.")

            addHeader("Chat")
            addRows([
                ConfigurableObject(
                    icon: "character.bubble",
                    title: "Chat Template",
                    explain: "The template used for new conversations. You can customize the system prompt and other parameters here. Also known as assistant.",
                    ephemeralAnnotation: .page { ChatTemplateListController() },
                ),
                InlineActivityStepsSetting.configurableObject,
            ])

            addHeader("Editor")
            addRows([
                EditorBehavior.useConfirmationOnSendConfigurableObject,
                EditorBehavior.pasteAsFileConfigurableObject,
            ])

            #if !targetEnvironment(macCatalyst)
                addHeader("Keyboard")
                addRow(ConfigurableObject(
                    icon: "keyboard",
                    title: "Keyboard",
                    explain: "Configure the FlowDown voice keyboard and select the subscription used for speech polishing.",
                    ephemeralAnnotation: .page { KeyboardSettingsController() },
                ).createView())

                addHeader("Translation")
                addRow(TranslationSettings.structuredTranslationConfigurableObject.createView())
            #endif
        }
    }
}
