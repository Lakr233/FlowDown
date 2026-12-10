import Foundation
import Storage
import SwiftUI
import UIKit

/// Holds `TranslationProviderModel` without conforming to `ObservableObject`, keeping footer `Menu` controls
/// isolated from streaming `@Published` updates.
private final class TranslationModelBox {
    let model: TranslationProviderModel
    init(model: TranslationProviderModel) { self.model = model }
}

struct TranslationInputSyncState: Equatable, Sendable {
    private(set) var activeInputText: String
    private(set) var lastTriggeredInputText: String?

    init(initialRawInputText: String = "") {
        activeInputText = Self.normalize(initialRawInputText)
        lastTriggeredInputText = nil
    }

    @discardableResult
    mutating func sync(incomingRawText: String) -> String? {
        let normalized = Self.normalize(incomingRawText)
        if !normalized.isEmpty { activeInputText = normalized }
        guard !activeInputText.isEmpty, activeInputText != lastTriggeredInputText else { return nil }
        lastTriggeredInputText = activeInputText
        return activeInputText
    }

    static func normalize(_ raw: String) -> String {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.contains("\n\n") { candidate = candidate.replacingOccurrences(of: "\n\n", with: "\n") }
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

    var inputText: String { inputSync.activeInputText }
    var normalizedIncomingInputText: String { TranslationInputSyncState.normalize(incomingInputText) }
    var selectedModel: TranslationModelOption? { models.first { $0.id == selectedModelIdentifier } ?? models.first }
    var canTranslate: Bool { selectedModel != nil && !inputText.isEmpty }
    var targetLanguage: String { selectedLanguageHint.isEmpty ? Locale.current.identifier : selectedLanguageHint }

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
        _modelBox = State(initialValue: TranslationModelBox(model: TranslationProviderModel(
            serviceFactory: serviceFactory, additionalPromptProvider: additionalPromptProvider, structuredTranslationProvider: structuredTranslationProvider,
        )))
        _selectedModelIdentifier = AppStorage(wrappedValue: "", "wiki.qaq.fd.tp.selectedModelIdentifier", store: defaults)
        _selectedLanguageHint = AppStorage(wrappedValue: "", "wiki.qaq.fd.tp.selectedLanguageHint", store: defaults)
    }

    var body: some View {
        VStack(spacing: 0) {
            TranslationProviderContentView(translationModel: modelBox.model, canTranslate: canTranslate, isInputTextEmpty: inputText.isEmpty, areModelsEmpty: models.isEmpty)
                .opacity(booting ? 0 : 1)
                .animation(.spring, value: booting)
            Divider().opacity(canTranslate ? 1 : 0)
            VStack(spacing: 8) {
                TranslationProviderErrorBanner(errorState: modelBox.model.errorState)
                footerControls
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
        }
        .onAppear {
            syncAndTranslate(normalizedIncomingInputText)
            guard !hasScheduledBootReveal else { return }
            hasScheduledBootReveal = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { booting = false }
        }
        .onChange(of: normalizedIncomingInputText) { _, newValue in syncAndTranslate(newValue) }
    }

    private var footerControls: some View {
        VStack(spacing: 8) {
            HStack {
                Menu {
                    ForEach(models) { model in
                        Toggle(model.displayName, isOn: Binding(get: { selectedModel?.id == model.id }, set: {
                            guard $0 else { return }
                            selectedModelIdentifier = model.id
                            translate()
                        }))
                    }
                } label: { iconButton("person", color: .primary) }
                    .menuStyle(.button).buttonStyle(.plain)
                    .accessibilityIdentifier("translation.modelMenuButton")

                Menu {
                    ForEach(CommonTranslationLanguage.allCases) { language in
                        Button(language.title) {
                            selectedLanguageHint = language.localizedDescription
                            translate()
                        }
                    }
                } label: { iconButton("globe", color: .primary) }
                    .menuStyle(.button).buttonStyle(.plain)
                    .accessibilityIdentifier("translation.languageMenuButton")

                Button { translate() } label: { iconButton("arrow.clockwise", color: .primary) }
                    .buttonStyle(.plain).accessibilityIdentifier("translation.retryButton")

                Button {
                    let text = modelBox.model.copyableResult
                    if !text.isEmpty { UIPasteboard.general.string = text }
                    onFinish()
                } label: { iconButton("doc.on.doc.fill", color: .accentColor, emphasized: true) }
                    .buttonStyle(.plain).accessibilityIdentifier("translation.copyButton")
            }
            .disabled(!canTranslate)
            .opacity(canTranslate ? 1.0 : 0.25)

            Text("\(selectedModel?.displayName ?? "") - \(targetLanguage)")
                .opacity(0.5).contentTransition(.numericText()).font(.caption).lineLimit(1).truncationMode(.tail)
        }
    }

    private func iconButton(_ icon: String, color: Color, emphasized: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: 12)
            .foregroundStyle(color.opacity(emphasized ? 0.2 : 0.1))
            .overlay { Image(systemName: icon).fontWeight(.semibold).fontDesign(.rounded).foregroundStyle(color) }
            .frame(height: 44)
    }

    private func syncAndTranslate(_ rawText: String) {
        if !models.contains(where: { $0.id == selectedModelIdentifier }) { selectedModelIdentifier = models.first?.id ?? "" }
        if let textToTranslate = inputSync.sync(incomingRawText: rawText) { translate(inputText: textToTranslate) }
    }

    func translate(inputText overrideInputText: String? = nil) {
        let resolvedInput = overrideInputText ?? inputText
        guard !resolvedInput.isEmpty, let model = selectedModel else { return }
        modelBox.model.translate(inputText: resolvedInput, model: model, language: targetLanguage)
    }

    static func extractInputText(from attributedText: AttributedString?) -> String {
        attributedText.map { NSAttributedString($0).string } ?? ""
    }
}

@MainActor
private struct TranslationProviderContentView: View {
    @ObservedObject var translationModel: TranslationProviderModel
    let canTranslate: Bool
    let isInputTextEmpty: Bool
    let areModelsEmpty: Bool

    var body: some View {
        if canTranslate {
            TranslationResultListView(
                revision: translationModel.translationRevision, isStructured: translationModel.activeModeIsStructured,
                plainText: translationModel.translationPlainResult, segments: translationModel.translationSegmentedResult,
                isTranslating: translationModel.isTranslating,
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                if isInputTextEmpty {
                    Text("Please select text to translate").multilineTextAlignment(.center)
                } else if areModelsEmpty {
                    Text("No models available for translation. Add a cloud model or enable Apple Intelligence PCC in FlowDown.").multilineTextAlignment(.center)
                }
            }
            .foregroundStyle(.secondary).padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

@MainActor
private struct TranslationProviderErrorBanner: View {
    @ObservedObject var errorState: TranslationProviderModel.ErrorState

    var body: some View {
        Group {
            if let message = errorState.message {
                Text(message).foregroundStyle(.red).font(.caption).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).transition(.opacity)
            }
        }
        .animation(.spring, value: errorState.message)
    }
}
