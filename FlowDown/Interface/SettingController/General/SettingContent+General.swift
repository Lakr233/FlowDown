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
            addRow(InlineActivityStepsSetting.configurableObject.createView())

            addHeader("Editor")
            addRows([
                EditorBehavior.useConfirmationOnSendConfigurableObject,
                EditorBehavior.pasteAsFileConfigurableObject,
            ])

            #if !targetEnvironment(macCatalyst)
                addHeader("Translation")
                addRow(TranslationSettings.structuredTranslationConfigurableObject.createView())
            #endif
        }
    }
}
