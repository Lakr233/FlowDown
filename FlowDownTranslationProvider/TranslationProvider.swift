//
//  TranslationProvider.swift
//  FlowDownTranslationProvider
//
//  Created by qaq on 13/12/2025.
//

import ExtensionKit
import SwiftUI
import TranslationUIProvider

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
