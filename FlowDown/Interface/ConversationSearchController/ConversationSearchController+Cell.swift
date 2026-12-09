//
//  ConversationSearchController+Cell.swift
//  FlowDown
//
//  Created by Alan Ye on 7/8/25.
//

import SnapKit
import Storage
import UIKit

extension SearchContentController {
    class SearchResultCell: UITableViewCell {
        static let reuseIdentifier = "SearchResultCell"

        let pillView = UIView()
        let iconView = UIImageView()
        let titleLabel = UILabel()
        let subtitleLabel = UILabel()
        let trailingLabel = UILabel()
        let rowStackView = UIStackView()
        let textStackView = UIStackView()

        var onHover: (() -> Void)?
        private var lastHoverLocation: CGPoint?

        private static let titleFont = UIFont.systemFont(ofSize: 14.5, weight: .semibold)
        private static let subtitleFont = UIFont.systemFont(ofSize: 12.5, weight: .regular)
        private static let subtitleHighlightFont = UIFont.systemFont(ofSize: 12.5, weight: .medium)
        private static let shortcutFont = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        private static let dateFont = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

        private static let highlightFillColor = UIColor { traitCollection in
            let alpha: CGFloat = traitCollection.userInterfaceStyle == .dark ? 0.11 : 0.075
            return UIColor.label.withAlphaComponent(alpha)
        }

        private static let matchHighlightBackground = UIColor.accent.withAlphaComponent(0.20)

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)

            backgroundColor = .clear
            contentView.backgroundColor = .clear
            selectionStyle = .none

            pillView.backgroundColor = .clear
            pillView.layer.cornerRadius = 10
            pillView.layer.cornerCurve = .continuous
            contentView.addSubview(pillView)
            pillView.snp.makeConstraints { make in
                make.top.equalToSuperview().offset(2)
                make.bottom.equalToSuperview().offset(-2)
                make.left.equalToSuperview().offset(8)
                make.right.equalToSuperview().offset(-8)
                make.height.greaterThanOrEqualTo(50)
            }

            iconView.contentMode = .scaleAspectFit
            iconView.layer.cornerRadius = 6
            iconView.layer.cornerCurve = .continuous
            iconView.clipsToBounds = true
            iconView.snp.makeConstraints { make in
                make.width.height.equalTo(28)
            }

            titleLabel.font = Self.titleFont
            titleLabel.textColor = .label
            titleLabel.numberOfLines = 1
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

            subtitleLabel.font = Self.subtitleFont
            subtitleLabel.textColor = .secondaryLabel
            subtitleLabel.numberOfLines = 1
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            subtitleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

            textStackView.axis = .vertical
            textStackView.spacing = 2
            textStackView.alignment = .fill
            textStackView.addArrangedSubview(titleLabel)
            textStackView.addArrangedSubview(subtitleLabel)
            textStackView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            textStackView.setContentHuggingPriority(.defaultLow, for: .horizontal)

            trailingLabel.font = Self.shortcutFont
            trailingLabel.textColor = .tertiaryLabel
            trailingLabel.textAlignment = .right
            trailingLabel.numberOfLines = 1
            trailingLabel.setContentHuggingPriority(.required, for: .horizontal)
            trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            rowStackView.axis = .horizontal
            rowStackView.spacing = 11
            rowStackView.alignment = .center
            rowStackView.addArrangedSubview(iconView)
            rowStackView.addArrangedSubview(textStackView)
            rowStackView.addArrangedSubview(trailingLabel)

            pillView.addSubview(rowStackView)
            rowStackView.snp.makeConstraints { make in
                make.left.equalToSuperview().offset(10)
                make.right.equalToSuperview().offset(-10)
                make.top.equalToSuperview().offset(7)
                make.bottom.equalToSuperview().offset(-7)
            }

            let hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            pillView.addGestureRecognizer(hoverGesture)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            pillView.backgroundColor = .clear
            titleLabel.attributedText = nil
            titleLabel.text = nil
            subtitleLabel.attributedText = nil
            subtitleLabel.text = nil
            subtitleLabel.isHidden = true
            trailingLabel.text = nil
            trailingLabel.isHidden = true
            onHover = nil
            lastHoverLocation = nil
        }

        func configure(
            with result: ConversationSearchResult,
            searchTerm: String,
            isHighlighted: Bool = false,
            shortcutNumber: Int? = nil,
            showsRelativeDate: Bool = false,
        ) {
            iconView.image = result.conversation.interfaceImage

            if result.matchType == .title, !searchTerm.isEmpty {
                titleLabel.attributedText = NSAttributedString.highlightedString(
                    text: result.conversation.title,
                    searchTerm: searchTerm,
                    baseAttributes: [
                        .font: Self.titleFont,
                        .foregroundColor: UIColor.label,
                    ],
                    highlightAttributes: [
                        .backgroundColor: Self.matchHighlightBackground,
                        .foregroundColor: UIColor.label,
                    ],
                )
            } else {
                titleLabel.attributedText = nil
                titleLabel.font = Self.titleFont
                titleLabel.textColor = .label
                titleLabel.text = result.conversation.title
            }

            if let preview = result.messagePreview,
               let cleanedPreview = ConversationManager.collapsedSingleLinePreview(from: preview)
            {
                subtitleLabel.isHidden = false
                if result.matchType == .message, !searchTerm.isEmpty {
                    subtitleLabel.attributedText = NSAttributedString.highlightedString(
                        text: cleanedPreview,
                        searchTerm: searchTerm,
                        baseAttributes: [
                            .font: Self.subtitleFont,
                            .foregroundColor: UIColor.secondaryLabel,
                        ],
                        highlightAttributes: [
                            .font: Self.subtitleHighlightFont,
                            .foregroundColor: UIColor.label,
                            .backgroundColor: Self.matchHighlightBackground,
                        ],
                    )
                } else {
                    subtitleLabel.attributedText = nil
                    subtitleLabel.font = Self.subtitleFont
                    subtitleLabel.textColor = .secondaryLabel
                    subtitleLabel.text = cleanedPreview
                }
            } else {
                subtitleLabel.attributedText = nil
                subtitleLabel.text = nil
                subtitleLabel.isHidden = true
            }

            if let shortcutNumber, (1 ... 9).contains(shortcutNumber) {
                trailingLabel.font = Self.shortcutFont
                trailingLabel.text = "⌘\(shortcutNumber)"
                trailingLabel.isHidden = false
            } else if showsRelativeDate {
                trailingLabel.font = Self.dateFont
                trailingLabel.text = Self.formatDate(result.conversation.creation)
                trailingLabel.isHidden = false
            } else {
                trailingLabel.text = nil
                trailingLabel.isHidden = true
            }

            updateHighlightState(isHighlighted, animated: false)
        }

        func updateHighlightState(_ isHighlighted: Bool, animated: Bool = true) {
            let targetColor = isHighlighted ? Self.highlightFillColor : .clear
            guard pillView.backgroundColor != targetColor else { return }

            if animated {
                UIView.animate(
                    withDuration: 0.08,
                    delay: 0,
                    options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
                ) {
                    self.pillView.backgroundColor = targetColor
                }
            } else {
                pillView.backgroundColor = targetColor
            }
        }

        @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
            let location = gesture.location(in: pillView)
            switch gesture.state {
            case .began:
                lastHoverLocation = location
                onHover?()
            case .changed:
                guard lastHoverLocation != location else { return }
                lastHoverLocation = location
                onHover?()
            default:
                lastHoverLocation = nil
            }
        }

        private static func formatDate(_ date: Date) -> String {
            let calendar = Calendar.current
            let now = Date()

            if calendar.isDateInToday(date) {
                let formatter = DateFormatter()
                formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "jm", options: 0, locale: Locale.current)
                return formatter.string(from: date)
            } else if calendar.isDateInYesterday(date) {
                return String(localized: "Yesterday")
            } else if let dayDifference = calendar.dateComponents([.day], from: date, to: now).day,
                      dayDifference >= 0,
                      dayDifference < 7
            {
                let formatter = DateFormatter()
                formatter.dateFormat = DateFormatter.dateFormat(
                    fromTemplate: "EEE",
                    options: 0,
                    locale: Locale.current,
                )
                return formatter.string(from: date)
            } else {
                let formatter = DateFormatter()
                formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: Locale.current)
                return formatter.string(from: date)
            }
        }
    }
}
