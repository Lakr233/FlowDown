//
//  TranslationSegment.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import Foundation

struct TranslationSegment: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let input: String
    let translated: String

    init(
        id: UUID = .init(),
        input: String,
        translated: String,
    ) {
        self.id = id
        self.input = input
        self.translated = translated
    }
}
