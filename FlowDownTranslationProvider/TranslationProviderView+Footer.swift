//
//  TranslationProviderView+Footer.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import SwiftUI
import UIKit

extension TranslationProviderView {
    private var controlText: String {
        "\(selectedModel?.displayName ?? "") - \(targetLanguage)"
    }

    var footer: some View {
        VStack(spacing: 8) {
            if let translationError = translationModel.translationError {
                Text(translationError.localizedDescription)
                    .foregroundStyle(.red)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            }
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
                        selectedModelIdentifier = model.id
                        translate()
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
                    selectedLanguageHint = language.localizedDescription
                    translate()
                }
            }
        } label: {
            IconButtonContainer(icon: "globe", foregroundColor: .primary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.languageMenuButton")

        Button {
            translate()
        } label: {
            IconButtonContainer(icon: "arrow.clockwise", foregroundColor: .primary)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.retryButton")

        Button {
            let text = translationModel.copyableResult
            if !text.isEmpty {
                UIPasteboard.general.string = text
            }
            onFinish()
        } label: {
            IconButtonContainer(icon: "doc.on.doc.fill", foregroundColor: .accentColor, isEmphasized: true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation.copyButton")
    }
}
