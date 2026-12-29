import MarkdownParser
import MarkdownView
import UIKit

/// A page of rows, one of which shows Markdown.
class MarkdownPageController: SettingPageController {
    let markdownContainerView = MarkdownContainerView()

    @discardableResult
    func setMarkdownContent(_ markdown: String) -> MarkdownTextView {
        var theme = MarkdownTheme()
        theme.align(to: UIFont.preferredFont(forTextStyle: .subheadline).pointSize)
        let package = MarkdownContent(repairing: MarkdownParser().parse(markdown), theme: theme)
        let markdownView = MarkdownTextView().with {
            $0.theme = theme
            $0.trackedScrollView = scrollView
            $0.setContentImmediately(package)
            $0.linkHandler = { [weak self] link, _, _ in self?.open(link) }
        }
        markdownContainerView.addSubview(markdownView)
        markdownView.snp.makeConstraints { $0.edges.equalToSuperview() }
        return markdownView
    }

    func open(_ link: LinkPayload) {
        MarkdownLinkTapHandler.handle(link, from: view, dismissingOnOpen: self)
    }
}

/// As tall as the Markdown in it needs to be at the width it gets.
class MarkdownContainerView: UIView {
    private var measuredWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let markdownView = subviews.first as? MarkdownTextView, bounds.width != measuredWidth else { return }
        measuredWidth = bounds.width
        markdownView.snp.remakeConstraints { make in
            make.edges.equalToSuperview()
            make.height.equalTo(markdownView.boundingSize(for: bounds.width).height)
        }
    }
}
