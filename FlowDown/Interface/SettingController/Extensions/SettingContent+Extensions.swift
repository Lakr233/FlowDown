#if !targetEnvironment(macCatalyst)
    import ConfigurableKit
    import UIKit

    extension SettingController.SettingContent {
        class ExtensionsController: SettingPageController {
            init() { super.init(title: "Extensions") }

            override func setupContentViews() {
                super.setupContentViews()
                addHeader("Keyboard")
                addRows([ConfigurableObject(
                    icon: "keyboard",
                    title: "FlowDown Keyboard",
                    explain: "Configure voice input for the FlowDown keyboard.",
                    ephemeralAnnotation: .page { KeyboardSettingsController() },
                )])

                addHeader("Translation")
                addRows([TranslationSettings.structuredTranslationConfigurableObject])
            }
        }
    }
#endif
