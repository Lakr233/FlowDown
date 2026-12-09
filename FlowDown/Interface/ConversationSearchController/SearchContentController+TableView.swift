//
//  SearchContentController+TableView.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import UIKit

extension SearchContentController: UITableViewDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        focusedIndexPath = indexPath
        selectResultAndDismiss(at: indexPath)
    }

    func tableView(
        _: UITableView,
        didUpdateFocusIn context: UITableViewFocusUpdateContext,
        with _: UIFocusAnimationCoordinator
    ) {
        if let nextIndexPath = context.nextFocusedIndexPath {
            updateHighlightedIndex(nextIndexPath, scrollToVisible: false)
        }
    }
}

extension SearchContentController: UITableViewDataSource {
    func numberOfSections(in _: UITableView) -> Int {
        1
    }

    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        searchResults.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: SearchResultCell.reuseIdentifier,
            for: indexPath,
        ) as? SearchResultCell else {
            assertionFailure()
            Logger.ui.errorFile("failed to dequeue cell for search results at \(indexPath)")
            return UITableViewCell()
        }
        let result = searchResults[indexPath.row]
        let isHighlighted = focusedIndexPath == indexPath
        let shortcutNumber: Int? = (showsShortcutBadges && indexPath.row < 9) ? (indexPath.row + 1) : nil
        cell.configure(
            with: result,
            searchTerm: trimmedQueryText,
            isHighlighted: isHighlighted,
            shortcutNumber: shortcutNumber,
            showsRelativeDate: !showsShortcutBadges,
        )
        cell.onHover = { [weak self, weak cell] in
            guard let self, let cell, let currentIndexPath = self.tableView.indexPath(for: cell) else {
                return
            }
            self.updateHighlightedIndex(currentIndexPath, scrollToVisible: false)
        }
        return cell
    }
}
