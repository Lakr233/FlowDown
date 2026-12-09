//
//  SearchContentController+SearchBar.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import UIKit

extension SearchContentController: UITextFieldDelegate {
    @objc func searchFieldTextDidChange() {
        updateClearButtonVisibility()

        let trimmed = trimmedQueryText
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(performSearch(query:)),
            object: nil,
        )

        guard !trimmed.isEmpty else {
            loadRecentConversations()
            return
        }

        perform(#selector(performSearch(query:)), with: trimmed, afterDelay: 0.06)
    }

    @objc func clearButtonTapped() {
        searchField.text = ""
        updateClearButtonVisibility()
        loadRecentConversations()
        searchField.becomeFirstResponder()
    }

    func updateClearButtonVisibility() {
        clearButton.isHidden = currentQueryText.isEmpty
    }

    func textFieldShouldReturn(_: UITextField) -> Bool {
        handleEnterKey()
        return false
    }
}
