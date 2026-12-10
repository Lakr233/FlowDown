import ExtensionKit
import Foundation
import SwiftUI
import TranslationUIProvider

func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    NSLog("%@", items.map { "\($0)" }.joined(separator: separator) + terminator)
}

@MainActor
class TranslationProviderExtension: TranslationUIProviderExtension {
    required init() {}

    var body: some TranslationUIProviderExtensionScene {
        TranslationUIProviderSelectedTextScene { context in
            TranslationProviderSceneView(context: context)
        }
    }
}

@MainActor
private struct TranslationProviderSceneView: View {
    let context: any TranslationUIProviderContext

    var body: some View {
        TranslationProviderView(
            inputText: TranslationProviderView.extractInputText(from: context.inputText),
            onFinish: { context.finish(translation: nil) },
        )
    }
}

print("[*] starting translation provider")
_ = scanTranslationModels()
try TranslationProviderExtension.main()
