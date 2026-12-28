#if !targetEnvironment(macCatalyst)
    import ConfigurableKit
    import UIKit

    extension SettingController.SettingContent {
        class ExtensionsController: SettingPageController {
            init() { super.init(title: "Extensions") }

            override func setupContentViews() {
                super.setupContentViews()
                addSeparator()
                addRows([
                    ConfigurableObject(
                        icon: "keyboard",
                        title: "Keyboard",
                        explain: "Configure the FlowDown voice keyboard and select the subscription used for speech polishing.",
                        ephemeralAnnotation: .page { KeyboardSettingsController() },
                    ),
                    TranslationSettings.structuredTranslationConfigurableObject,
                ])
            }
        }
    }
#endif
