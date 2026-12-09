//
//  SearchContentController+Shortcuts.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import Foundation

extension SearchContentController: KeyboardNavigationDelegate {
    func didPressUpArrow() {
        guard !searchResults.isEmpty else { return }

        if var currentIndex = focusedIndexPath {
            currentIndex.row = max(currentIndex.row - 1, 0)
            updateHighlightedIndex(currentIndex, scrollToVisible: true)
        } else {
            updateHighlightedIndex(IndexPath(row: searchResults.count - 1, section: 0), scrollToVisible: true)
        }
    }

    func didPressDownArrow() {
        guard !searchResults.isEmpty else { return }

        if var currentIndex = focusedIndexPath {
            currentIndex.row = min(currentIndex.row + 1, searchResults.count - 1)
            updateHighlightedIndex(currentIndex, scrollToVisible: true)
        } else {
            updateHighlightedIndex(IndexPath(row: 0, section: 0), scrollToVisible: true)
        }
    }

    func didPressEscape() {
        dismissPanel(selecting: nil)
    }

    func didPressCommandNumber(_ number: Int) {
        let index = number - 1
        guard index >= 0, index < searchResults.count else { return }
        selectResultAndDismiss(at: IndexPath(row: index, section: 0))
    }
}
