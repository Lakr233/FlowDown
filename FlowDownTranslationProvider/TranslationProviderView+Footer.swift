//
//  TranslationProviderView+Footer.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import SwiftUI

@MainActor
struct TranslationProviderErrorBanner: View {
    @ObservedObject var errorState: TranslationProviderModel.ErrorState

    var body: some View {
        Group {
            if let message = errorState.message {
                Text(message)
                    .foregroundStyle(.red)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            }
        }
        .animation(.spring, value: errorState.message)
    }
}

@MainActor
struct TranslationProviderFooterControls: View {
    let models: [TranslationModelOption]
    let selectedModel: TranslationModelOption?
    let targetLanguage: String
    let canTranslate: Bool
    let onSelectModel: (String) -> Void
    let onSelectLanguage: (String) -> Void
    let onRetry: () -> Void
    let onCopy: () -> Void

    private var controlText: String {
        "\(selectedModel?.displayName ?? "") - \(targetLanguage)"
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                buttons
            }
            .disabled(!canTranslate)
            .opacity(canTranslate ? 1.0 : 0.25)
            Text(controlText)
                .opacity(0.5)
                .contentTransition(.numericText())
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        Menu {
            ForEach(models) { model in
                Toggle(model.displayName, isOn: .init(get: {
                    selectedModel?.id == model.id
                }, set: { newValue in
                    if newValue {
                        onSelectModel(model.id)
                    }
                }))
            }
        } label: {
            IconButtonContainer(icon: "person", foregroundColor: .primary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.modelMenuButton")

        Menu {
            ForEach(CommonTranslationLanguage.allCases) { language in
                Button(language.title) {
                    onSelectLanguage(language.localizedDescription)
                }
            }
        } label: {
            IconButtonContainer(icon: "globe", foregroundColor: .primary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.languageMenuButton")

        Button {
            onRetry()
        } label: {
            IconButtonContainer(icon: "arrow.clockwise", foregroundColor: .primary)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.retryButton")

        Button {
            onCopy()
        } label: {
            IconButtonContainer(icon: "doc.on.doc.fill", foregroundColor: .accentColor, isEmphasized: true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.copyButton")
    }
}
