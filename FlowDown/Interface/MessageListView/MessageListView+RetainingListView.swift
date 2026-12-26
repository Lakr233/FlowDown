import ListViewKit
import MarkdownParser
import MarkdownView
import QuartzCore
import Storage
import UIKit

extension MessageListView {
    private struct MarkdownCacheKey: Equatable {
        let contentHash: Int
        let isStreaming: Bool
        let theme: MarkdownTheme
        init(message: MessageRepresentation, theme: MarkdownTheme) {
            contentHash = message.content.hashValue
            isStreaming = message.isStreaming
            self.theme = theme
        }
    }

    // Retains each entry's row view off-screen so remounting skips Markdown rebuilds.
    final class RetainingListView: ListView<Entry> {
        static let preparationBudget: CFTimeInterval = 0.004
        static let widthSettleDelay: TimeInterval = 0.15

        var preparedRowHeight: ((Entry, CGFloat) -> CGFloat?)?
        private var retainedRows: [Entry.ID: (view: ListRowView, registration: Int)] = [:]
        private var recyclingEntryID: Entry.ID?
        private var mountingEntryID: Entry.ID?
        private var preparationWidth: CGFloat = 0
        private var rowsSkippedByPreparation: Set<Entry.ID> = []
        private var preparationTimer: Timer?
        private var isPreparationScheduled = false

        /// As in a table view: a scroll takes the finger from whatever row content it is on, a button too. Without it, lifting
        /// the finger opened the picture, the file or the error it was on.
        override func touchesShouldCancel(in _: UIView) -> Bool { true }

        func landOnEnd() { if let last = content.indices.last { scrollToRow(at: last, at: .bottom, animated: false) } }
        var mountedAndRetainedRows: [ListRowView] { visibleRowViews + retainedRows.values.map(\.view) }
        func row(for identifier: Entry.ID) -> ListRowView? { rowView(for: identifier) ?? retainedRows[identifier]?.view }
        func keep(_ view: ListRowView, for identifier: Entry.ID, registration: Int) {
            if row(for: identifier) == nil { retainedRows[identifier] = (view, registration) }
        }

        override func recycleRow(with identifier: Entry.ID) -> ListRowView? {
            recyclingEntryID = identifier
            defer { recyclingEntryID = nil }
            return super.recycleRow(with: identifier)
        }
        override func enqueueReusableRowView(_ view: ListRowView, forRegistrationAt registrationIndex: Int) {
            guard let recyclingEntryID else {
                super.enqueueReusableRowView(view, forRegistrationAt: registrationIndex)
                return
            }
            retainedRows[recyclingEntryID] = (view, registrationIndex)
        }
        override func mountRowView(at index: Int) {
            mountingEntryID = content[index].id
            defer { mountingEntryID = nil }
            super.mountRowView(at: index)
        }
        override func dequeueReusableRowView(forRegistrationAt registrationIndex: Int) -> ListRowView? {
            guard let mountingEntryID, let row = retainedRows.removeValue(forKey: mountingEntryID), row.registration == registrationIndex else { return nil }
            return row.view
        }
        override func apply(_ newItems: [Entry], animated: Bool = false) {
            super.apply(newItems, animated: animated)
            let ids = Set(newItems.map(\.id))
            retainedRows = retainedRows.filter { ids.contains($0.key) }
        }
        override func reloadData() {
            retainedRows.removeAll()
            super.reloadData()
        }

        override func layoutContent() {
            super.layoutContent()
            // Notify tiled replies (>4096pt) that list layout moved them without scrolling.
            for case let row as AiMessageView in visibleRowViews { row.updateTilesAfterListLayout() }
            let width = bounds.width
            guard width > 0, width != preparationWidth else { return }
            preparationWidth = width
            rowsSkippedByPreparation.removeAll()
            preparationTimer?.invalidate()
            let timer = Timer(timeInterval: Self.widthSettleDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.preparationTimer = nil
                    self?.schedulePreparation()
                }
            }
            RunLoop.main.add(timer, forMode: .default)
            preparationTimer = timer
        }

        private func schedulePreparation() {
            guard !isPreparationScheduled else { return }
            isPreparationScheduled = true
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isPreparationScheduled = false
                    if self.prepareRetainedRows(budget: Self.preparationBudget) { self.schedulePreparation() }
                }
            }
        }

        @discardableResult
        func prepareRetainedRows(budget: CFTimeInterval) -> Bool {
            guard let preparedRowHeight, preparationWidth > 0 else { return false }
            let width = preparationWidth
            let stale = retainedRows.filter { $1.view.bounds.width != width && !rowsSkippedByPreparation.contains($0) }
            guard !stale.isEmpty else { return false }
            let viewportMidY = contentOffset.y + bounds.height / 2
            let pending = content.enumerated().compactMap { index, item -> (distance: CGFloat, index: Int, view: ListRowView)? in
                stale[item.id].map { (abs(rectForRow(at: index).midY - viewportMidY), index, $0.view) }
            }.sorted { $0.distance < $1.distance }
            let deadline = CACurrentMediaTime() + budget
            for (offset, row) in pending.enumerated() {
                if offset > 0, CACurrentMediaTime() >= deadline { return true }
                let item = content[row.index]
                guard let height = preparedRowHeight(item, width) else {
                    rowsSkippedByPreparation.insert(item.id)
                    continue
                }
                row.view.frame.size = CGSize(width: width, height: height)
                row.view.layoutIfNeeded()
            }
            return false
        }
    }

    final class MarkdownPackageCache {
        typealias MessageIdentifier = Message.ID
        private var cache: [MessageIdentifier: (key: MarkdownCacheKey, content: MarkdownContent)] = [:]
        private let lock = NSLock()

        func package(for message: MessageRepresentation, theme: MarkdownTheme) -> MarkdownContent {
            let key = MarkdownCacheKey(message: message, theme: theme)
            if let entry = lock.withLock({ cache[message.id] }), entry.key == key { return entry.content }
            let result = MarkdownParser().parse(message.content, isStreaming: message.isStreaming)
            let work = { @MainActor in MarkdownContent(repairing: result, theme: theme) }
            let content = Thread.isMainThread
                ? MainActor.assumeIsolated { work() }
                : DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
            lock.withLock { cache[message.id] = (key, content) }
            return content
        }
    }

    final class MarkdownSizingViewPool {
        private let limit = 24
        private var entries: [Message.ID: (key: MarkdownCacheKey, view: MarkdownStreamView)] = [:]
        private var recentlyUsed: [Message.ID] = []

        func view(for message: MessageRepresentation, theme: MarkdownTheme, content: () -> MarkdownContent) -> MarkdownStreamView {
            let key = MarkdownCacheKey(message: message, theme: theme)
            if let entry = entries[message.id], entry.key == key {
                touch(message.id)
                return entry.view
            }
            let view = entries[message.id]?.view ?? ChatMarkdownView().with { $0.defersLayoutDuringContentUpdate = true }
            view.setContentImmediately(content(), theme: theme)
            entries[message.id] = (key, view)
            touch(message.id)
            while recentlyUsed.count > limit { entries.removeValue(forKey: recentlyUsed.removeFirst())?.view.reset() }
            return view
        }
        func removeAll() {
            entries.values.forEach { $0.view.reset() }
            entries.removeAll()
            recentlyUsed.removeAll()
        }
        private func touch(_ identifier: Message.ID) {
            if let index = recentlyUsed.firstIndex(of: identifier) { recentlyUsed.remove(at: index) }
            recentlyUsed.append(identifier)
        }
    }
}
