import AlignedCollectionViewFlowLayout
import Combine
import ConfigurableKit
import SnapKit
import UIKit

final class EmojiProvider {
    struct Emoji: Codable, Hashable {
        var emoji, description, category: String
        var aliases, tags: [String]
    }

    static let bundledEmoji: [String: [Emoji]] = {
        guard let url = Bundle.main.url(forResource: "Emoji", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let array = try? JSONDecoder().decode([Emoji].self, from: data)
        else {
            assertionFailure("invalid resources")
            return [:]
        }
        return Dictionary(grouping: array, by: \.category)
    }()

    @TypedStorage(key: "EmojiPicker.RecentEmoji", defaultValue: [])
    var recentEmoji: [String]

    func insertRecentUsed(emoji: String) { recentEmoji = Array(([emoji] + recentEmoji.filter { $0 != emoji }).prefix(50)) }
}

final class EmojiPickerViewController: UIViewController, UIPopoverPresentationControllerDelegate, UISearchBarDelegate, UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout {
    private typealias Section = (title: String, emojis: [EmojiProvider.Emoji])

    private let collectionView: UICollectionView
    private let searchBar = UISearchBar()
    private let provider = EmojiProvider()
    private var rawSections: [Section] = []
    private var sections: [Section] = []
    @Published private var searchText = ""
    private var cancellable = Set<AnyCancellable>()
    private var selectingEmoji: ((EmojiProvider.Emoji) -> Void)?

    init(sourceView: UIView, selectingEmoji: @escaping (EmojiProvider.Emoji) -> Void) {
        let layout = AlignedCollectionViewFlowLayout(horizontalAlignment: .justified, verticalAlignment: .center).with {
            $0.minimumInteritemSpacing = 4
            $0.minimumLineSpacing = 4
            $0.sectionHeadersPinToVisibleBounds = true
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout).with {
            $0.register(EmojiPickerCell.self, forCellWithReuseIdentifier: "EmojiCell")
            $0.register(EmojiPickerSectionHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "EmojiHeader")
            $0.contentInset = UIEdgeInsets(top: 0, left: 8, bottom: 8, right: 8)
            $0.backgroundColor = .clear
            $0.clipsToBounds = true
        }
        self.selectingEmoji = selectingEmoji
        super.init(nibName: nil, bundle: nil)

        modalPresentationStyle = .popover
        preferredContentSize = CGSize(width: 400, height: 300)
        popoverPresentationController?.with {
            $0.delegate = self
            $0.sourceView = sourceView
            $0.sourceRect = sourceView.bounds.insetBy(dx: -4, dy: -4)
            $0.permittedArrowDirections = .any
        }
        let bg = UIView().with { $0.backgroundColor = .background }
        searchBar.with {
            $0.backgroundImage = UIImage()
            $0.placeholder = String(localized: "Search Emoji")
            $0.searchTextField.autocorrectionType = .no
            $0.searchTextField.autocapitalizationType = .none
            $0.clipsToBounds = true
            $0.delegate = self
        }
        collectionView.dataSource = self
        collectionView.delegate = self
        [bg, searchBar, collectionView].forEach(view.addSubview)
        bg.snp.makeConstraints { $0.edges.equalToSuperview().inset(-128) }

        $searchText
            .throttle(for: .seconds(0.5), scheduler: DispatchQueue(label: "search"), latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self else { return }
                let query = text.lowercased()
                sections = query.isEmpty ? rawSections : rawSections.compactMap { section in
                    let titleMatches = section.title.lowercased().contains(query)
                    let matches = section.emojis.filter { e in
                        titleMatches || e.emoji.lowercased().contains(query)
                            || (!e.emoji.hasPrefix(":") && e.description.lowercased().contains(query))
                            || e.aliases.contains { $0.lowercased().contains(query) }
                            || e.tags.contains { $0.lowercased().contains(query) }
                    }
                    return matches.isEmpty ? nil : (section.title, matches)
                }
                collectionView.reloadData()
            }
            .store(in: &cancellable)

        let bundled = EmojiProvider.bundledEmoji
        let byEmoji = Dictionary(bundled.values.joined().map { ($0.emoji, $0) }, uniquingKeysWith: { first, _ in first })
        let recent = provider.recentEmoji.compactMap { byEmoji[$0] }
        rawSections = (recent.isEmpty ? [] : [(String(localized: "Recent Used"), recent)]) + bundled.keys.sorted().compactMap { key in
            guard let emojis = bundled[key], !emojis.isEmpty else { return nil }
            return (key.isEmpty ? String(localized: "Ungrouped") : key, emojis.sorted { $0.emoji < $1.emoji })
        }
        sections = rawSections
        collectionView.reloadData()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    func adaptivePresentationStyle(for _: UIPresentationController, traitCollection _: UITraitCollection) -> UIModalPresentationStyle { .none }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let content = view.bounds.inset(by: view.safeAreaInsets)
        let searchHeight = searchBar.intrinsicContentSize.height
        searchBar.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: searchHeight)
        collectionView.frame = CGRect(x: content.minX, y: content.minY + searchHeight, width: content.width, height: content.height - searchHeight)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        selectingEmoji = nil
    }

    func searchBar(_: UISearchBar, textDidChange searchText: String) { self.searchText = searchText }
    func numberOfSections(in _: UICollectionView) -> Int { sections.count }
    func collectionView(_: UICollectionView, numberOfItemsInSection section: Int) -> Int { sections[safe: section]?.emojis.count ?? 0 }
    func collectionView(_: UICollectionView, layout _: UICollectionViewLayout, sizeForItemAt _: IndexPath) -> CGSize { CGSize(width: 44, height: 44) }
    func collectionView(_: UICollectionView, layout _: UICollectionViewLayout, referenceSizeForHeaderInSection _: Int) -> CGSize { CGSize(width: 200, height: 20) }

    func collectionView(_ cv: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: "EmojiCell", for: indexPath) as? EmojiPickerCell ?? EmojiPickerCell()
        cell.label.text = sections[safe: indexPath.section]?.emojis[safe: indexPath.row]?.emoji ?? ""
        return cell
    }

    func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let emoji = sections[safe: indexPath.section]?.emojis[safe: indexPath.row] else { return }
        provider.insertRecentUsed(emoji: emoji.emoji)
        selectingEmoji?(emoji)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        dismiss(animated: true)
    }

    func collectionView(_ cv: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let header = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "EmojiHeader", for: indexPath) as? EmojiPickerSectionHeader ?? EmojiPickerSectionHeader()
        header.label.text = sections[safe: indexPath.section].map { NSLocalizedString($0.title, comment: "Emoji Category") } ?? ""
        return header
    }
}

private final class EmojiPickerCell: UICollectionViewCell {
    let label = UILabel().with {
        $0.font = .systemFont(ofSize: 32)
        $0.textAlignment = .center
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
    }
}

private final class EmojiPickerSectionHeader: UICollectionReusableView {
    let label = UILabel().with {
        $0.font = .systemFont(ofSize: 12, weight: .semibold)
        $0.alpha = 0.5
    }
    private let effect = UIVisualEffectView(effect: UIBlurEffect(style: .regular))

    override init(frame: CGRect) {
        super.init(frame: frame)
        [effect, label].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: UIEdgeInsets(horizontal: 4, vertical: 0))
        effect.frame = bounds.inset(by: UIEdgeInsets(horizontal: -50, vertical: 0))
    }
}

// Keep emoji category anchors visible to String Catalog extraction for dynamic NSLocalizedString lookups.
private let emojiCategoryLocalizationAnchors = [
    NSLocalizedString("Activities", comment: "Emoji Category"), NSLocalizedString("Animals & Nature", comment: "Emoji Category"), NSLocalizedString("Flags", comment: "Emoji Category"),
    NSLocalizedString("Food & Drink", comment: "Emoji Category"), NSLocalizedString("Objects", comment: "Emoji Category"), NSLocalizedString("People & Body", comment: "Emoji Category"),
    NSLocalizedString("Smileys & Emotion", comment: "Emoji Category"), NSLocalizedString("Symbols", comment: "Emoji Category"), NSLocalizedString("Travel & Places", comment: "Emoji Category"),
]
