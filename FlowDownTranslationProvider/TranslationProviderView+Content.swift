//
//  TranslationProviderView+Content.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import SwiftUI

extension TranslationProviderView {
    @ViewBuilder
    var content: some View {
        if canTranslate {
            TranslationResultListView(
                revision: translationModel.translationRevision,
                isStructured: translationModel.activeModeIsStructured,
                plainText: translationModel.translationPlainResult,
                segments: translationModel.translationSegmentedResult,
                isTranslating: translationModel.isTranslating,
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                if inputText.isEmpty {
                    Text("Please select text to translate")
                        .multilineTextAlignment(.center)
                } else if models.isEmpty {
                    Text("No models available for translation. Add a cloud model or enable Apple Intelligence PCC in FlowDown.")
                        .multilineTextAlignment(.center)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
