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

/// Tracks normalized active input text across asynchronous `TranslationUIProviderContext.inputText` updates.
struct TranslationInputSyncState: Equatable, Sendable {
    private(set) var activeInputText: String
    private(set) var lastTriggeredInputText: String?

    init(initialRawInputText: String = "") {
        activeInputText = Self.normalize(initialRawInputText)
        lastTriggeredInputText = nil
    }

    /// Synchronizes an incoming raw text value from the host context.
    ///
    /// - Keeps an already non-empty `activeInputText` intact when an empty/`nil` update arrives late.
    /// - Returns the normalized input text when a new translation should be started, or `nil` when
    ///   no translation should be triggered.
    @discardableResult
    mutating func sync(incomingRawText: String) -> String? {
        let normalized = Self.normalize(incomingRawText)
        if !normalized.isEmpty {
            activeInputText = normalized
        }
        guard !activeInputText.isEmpty, activeInputText != lastTriggeredInputText else {
            return nil
        }
        lastTriggeredInputText = activeInputText
        return activeInputText
    }

    static func normalize(_ raw: String) -> String {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.contains("\n\n") {
            candidate = candidate.replacingOccurrences(of: "\n\n", with: "\n")
        }
        return candidate
    }
}

@MainActor
struct TranslationProviderView: View {
    let incomingInputText: String
    let models: [TranslationModelOption]
    let onFinish: () -> Void

    @State private var inputSync: TranslationInputSyncState
    @State private var modelBox: TranslationModelBox
    @AppStorage var selectedModelIdentifier: String
    @AppStorage var selectedLanguageHint: String
    @State private var hasScheduledBootReveal = false
    @State var booting = true

    var inputText: String {
        inputSync.activeInputText
    }

    var normalizedIncomingInputText: String {
        Self.normalizeInputText(incomingInputText)
    }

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
        inputText: String,
        availableModels: [TranslationModelOption]? = nil,
        serviceFactory: TranslationProviderModel.ServiceFactory? = nil,
        additionalPromptProvider: TranslationProviderModel.AdditionalPromptProvider? = nil,
        structuredTranslationProvider: TranslationProviderModel.StructuredTranslationProvider? = nil,
        defaults: UserDefaults = .standard,
        onFinish: @escaping () -> Void = {},
    ) {
        incomingInputText = inputText
        models = availableModels ?? scanTranslationModels()
        self.onFinish = onFinish
        _inputSync = State(initialValue: TranslationInputSyncState(initialRawInputText: inputText))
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
            ensureSelectedModelIdentifier()
            syncIncomingInputText(normalizedIncomingInputText)
            guard !hasScheduledBootReveal else { return }
            hasScheduledBootReveal = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                booting = false
            }
        }
        .onChange(of: normalizedIncomingInputText) { _, newValue in
            ensureSelectedModelIdentifier()
            syncIncomingInputText(newValue)
        }
    }

    private func ensureSelectedModelIdentifier() {
        if models.first(where: { $0.id == selectedModelIdentifier }) == nil {
            selectedModelIdentifier = models.first?.id ?? ""
        }
    }

    private func syncIncomingInputText(_ rawText: String) {
        guard let textToTranslate = inputSync.sync(incomingRawText: rawText) else { return }
        translate(inputText: textToTranslate)
    }

    func translate(inputText overrideInputText: String? = nil) {
        let resolvedInput = overrideInputText ?? inputText
        guard !resolvedInput.isEmpty, let model = selectedModel else { return }
        modelBox.model.translate(
            inputText: resolvedInput,
            model: model,
            language: targetLanguage,
        )
    }

    static func extractInputText(from attributedText: AttributedString?) -> String {
        attributedText.map { NSAttributedString($0).string } ?? ""
    }

    static func normalizeInputText(_ raw: String) -> String {
        TranslationInputSyncState.normalize(raw)
    }
}
