//
//  SearchContentController+HolderViews.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import SnapKit
import UIKit

extension SearchContentController {
    func setupStatusView() {
        statusView.backgroundColor = .clear
        statusView.isUserInteractionEnabled = false

        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.spacing = 4
        stackView.alignment = .center

        statusTitleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        statusTitleLabel.textColor = .secondaryLabel
        statusTitleLabel.textAlignment = .center
        statusTitleLabel.numberOfLines = 1

        statusSubtitleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        statusSubtitleLabel.textColor = .tertiaryLabel
        statusSubtitleLabel.textAlignment = .center
        statusSubtitleLabel.numberOfLines = 2

        stackView.addArrangedSubview(statusTitleLabel)
        stackView.addArrangedSubview(statusSubtitleLabel)

        statusView.addSubview(stackView)
        stackView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.left.greaterThanOrEqualToSuperview().offset(24)
            make.right.lessThanOrEqualToSuperview().offset(-24)
            make.width.lessThanOrEqualTo(320)
        }

        view.addSubview(statusView)
        statusView.snp.makeConstraints { make in
            make.edges.equalTo(tableView)
        }

        statusView.isHidden = true
    }

    func updateStatusView() {
        let hasQuery = !trimmedQueryText.isEmpty
        let hasResults = !searchResults.isEmpty

        if hasResults {
            statusView.isHidden = true
            tableView.isHidden = false
            return
        }

        tableView.isHidden = true
        statusView.isHidden = false

        if hasQuery {
            statusTitleLabel.text = String(localized: "No Results")
            statusSubtitleLabel.text = String(localized: "Check the spelling or try a new search.")
            statusSubtitleLabel.isHidden = false
        } else {
            statusTitleLabel.text = String(localized: "No conversations found.")
            statusSubtitleLabel.text = nil
            statusSubtitleLabel.isHidden = true
        }
    }
}
