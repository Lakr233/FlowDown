//
//  BrandingLabel.swift
//  FlowDown
//
//  Created by 秋星桥 on 2024/12/31.
//

import GlyphixTextFx
import UIKit

class BrandingLabel: GlyphixTextLabel {
    /// The app's name inside the app, the same in every language.
    nonisolated static let brandingName = "FlowDown"

    /// Where the removed Edit Branding Name setting saved a custom name.
    nonisolated static let retiredBrandingTextKey = "BrandingLabel.Text"

    /// Deletes a custom name saved by the removed setting; once gone, this does nothing.
    nonisolated static func removeRetiredBrandingText(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: retiredBrandingTextKey)
    }

    init() {
        super.init(frame: .zero)
        textColor = .label
        font = .systemFont(ofSize: UIFont.labelFontSize, weight: .semibold)
        isBlurEffectEnabled = true
        countsDown = true
        text = BrandingLabel.brandingName

        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        updateBrandingLabel()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    func updateBrandingLabel() {
        text = BrandingLabel.brandingName
        sizeToFit() // Ensure the label resizes to fit the new text
    }
}
