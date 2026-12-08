//
//  TranslationProviderView+Content.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import SwiftUI

@MainActor
struct TranslationProviderContentView: View {
    @ObservedObject var translationModel: TranslationProviderModel
    let canTranslate: Bool
    let isInputTextEmpty: Bool
    let areModelsEmpty: Bool

    var body: some View {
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
                if isInputTextEmpty {
                    Text("Please select text to translate")
                        .multilineTextAlignment(.center)
                } else if areModelsEmpty {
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
