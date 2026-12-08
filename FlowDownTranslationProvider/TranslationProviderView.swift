//
//  TranslationProviderView.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import Storage
import SwiftUI
import UIKit

/// Holds `TranslationProviderModel` without conforming to `ObservableObject`,
/// keeping `TranslationProviderView` and its footer `Menu` controls completely
/// isolated from streaming `@Published` updates.
private final class TranslationModelBox {
    let model: TranslationProviderModel

    init(model: TranslationProviderModel) {
        self.model = model
    }
}

@MainActor
struct TranslationProviderView: View {
    let models: [TranslationModelOption]
    let onFinish: () -> Void

    @State var inputText: String
    @State private var modelBox: TranslationModelBox
    @AppStorage var selectedModelIdentifier: String
    @AppStorage var selectedLanguageHint: String
    @State var translateOnAppear = true
    @State var booting = true

    var selectedModel: TranslationModelOption? {
        models.first { $0.id == selectedModelIdentifier } ?? models.first
    }

    var canTranslate: Bool {
        selectedModel != nil && !inputText.isEmpty
    }

    var targetLanguage: String {
        selectedLanguageHint.isEmpty ? Locale.current.identifier : selectedLanguageHint
    }

    init(
        initialInputText: String,
        availableModels: [TranslationModelOption]? = nil,
        serviceFactory: TranslationProviderModel.ServiceFactory? = nil,
        additionalPromptProvider: TranslationProviderModel.AdditionalPromptProvider? = nil,
        structuredTranslationProvider: TranslationProviderModel.StructuredTranslationProvider? = nil,
        defaults: UserDefaults = .standard,
        onFinish: @escaping () -> Void = {},
    ) {
        models = availableModels ?? scanTranslationModels()
        self.onFinish = onFinish
        _inputText = State(initialValue: Self.normalizeInputText(initialInputText))
        let model = TranslationProviderModel(
            serviceFactory: serviceFactory,
            additionalPromptProvider: additionalPromptProvider,
            structuredTranslationProvider: structuredTranslationProvider,
        )
        _modelBox = State(initialValue: TranslationModelBox(model: model))
        _selectedModelIdentifier = AppStorage(
            wrappedValue: "",
            "wiki.qaq.fd.tp.selectedModelIdentifier",
            store: defaults,
        )
        _selectedLanguageHint = AppStorage(
            wrappedValue: "",
            "wiki.qaq.fd.tp.selectedLanguageHint",
            store: defaults,
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            TranslationProviderContentView(
                translationModel: modelBox.model,
                canTranslate: canTranslate,
                isInputTextEmpty: inputText.isEmpty,
                areModelsEmpty: models.isEmpty,
            )
            .opacity(booting ? 0 : 1)
            .animation(.spring, value: booting)
            Divider()
                .opacity(canTranslate ? 1 : 0)
            VStack(spacing: 8) {
                TranslationProviderErrorBanner(errorState: modelBox.model.errorState)
                TranslationProviderFooterControls(
                    models: models,
                    selectedModel: selectedModel,
                    targetLanguage: targetLanguage,
                    canTranslate: canTranslate,
                    onSelectModel: { modelID in
                        selectedModelIdentifier = modelID
                        translate()
                    },
                    onSelectLanguage: { language in
                        selectedLanguageHint = language
                        translate()
                    },
                    onRetry: {
                        translate()
                    },
                    onCopy: {
                        let text = modelBox.model.copyableResult
                        if !text.isEmpty {
                            UIPasteboard.general.string = text
                        }
                        onFinish()
                    },
                )
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 12)
        }
        .onAppear {
            guard translateOnAppear else { return }
            translateOnAppear = false
            if models.first(where: { $0.id == selectedModelIdentifier }) == nil {
                selectedModelIdentifier = models.first?.id ?? ""
            }
            translate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                booting = false
            }
        }
    }

    func translate() {
        guard canTranslate, let model = selectedModel else { return }
        modelBox.model.translate(
            inputText: inputText,
            model: model,
            language: targetLanguage,
        )
    }

    static func normalizeInputText(_ raw: String) -> String {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.contains("\n\n") {
            candidate = candidate.replacingOccurrences(of: "\n\n", with: "\n")
        }
        return candidate
    }
}
