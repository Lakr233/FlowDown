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
            TranslationProviderView(
                initialInputText: context.inputText.map { NSAttributedString($0).string } ?? "",
                onFinish: { context.finish(translation: nil) },
            )
        }
    }
}
