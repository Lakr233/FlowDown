//
//  TranslationProviderView.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import Storage
import SwiftUI

@MainActor
struct TranslationProviderView: View {
    let models: [TranslationModelOption]
    let onFinish: () -> Void

    @State var inputText: String
    @StateObject var translationModel: TranslationProviderModel
    @AppStorage var selectedModelIdentifier: String
    @AppStorage var selectedLanguageHint: String
    @AppStorage var structuredTranslation: Bool
    @State var translateOnAppear = true
    @State var booting = true

    var selectedModel: TranslationModelOption? {
        models.first { $0.id == selectedModelIdentifier } ?? models.first
    }

    var canTranslate: Bool {
        selectedModel != nil && !inputText.isEmpty
    }

    var selectedModelSupportsTools: Bool {
        selectedModel?.supportsTools ?? false
    }

    var effectiveStructuredTranslation: Bool {
        structuredTranslation && selectedModelSupportsTools
    }

    var targetLanguage: String {
        selectedLanguageHint.isEmpty ? Locale.current.identifier : selectedLanguageHint
    }

    init(
        initialInputText: String,
        availableModels: [TranslationModelOption]? = nil,
        serviceFactory: TranslationProviderModel.ServiceFactory? = nil,
        additionalPromptProvider: TranslationProviderModel.AdditionalPromptProvider? = nil,
        defaults: UserDefaults = .standard,
        onFinish: @escaping () -> Void = {},
    ) {
        models = availableModels ?? scanTranslationModels()
        self.onFinish = onFinish
        _inputText = State(initialValue: Self.normalizeInputText(initialInputText))
        _translationModel = StateObject(
            wrappedValue: TranslationProviderModel(
                serviceFactory: serviceFactory,
                additionalPromptProvider: additionalPromptProvider,
            ),
        )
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
        _structuredTranslation = AppStorage(
            wrappedValue: false,
            "wiki.qaq.fd.tp.structuredTranslation",
            store: defaults,
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                .opacity(booting ? 0 : 1)
                .animation(.spring, value: booting)
            Divider()
                .opacity(canTranslate ? 1 : 0)
            footer
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 12)
        }
        .animation(.spring, value: translationModel.translationError?.localizedDescription)
        .animation(.spring, value: translationModel.isTranslating)
        .animation(.spring, value: selectedModelIdentifier)
        .animation(.spring, value: selectedLanguageHint)
        .animation(.spring, value: structuredTranslation)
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
        translationModel.translate(
            inputText: inputText,
            model: model,
            language: targetLanguage,
            structured: effectiveStructuredTranslation,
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
