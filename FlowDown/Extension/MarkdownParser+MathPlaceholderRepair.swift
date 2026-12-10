import MarkdownParser
import MarkdownView

extension MarkdownContent {
    @MainActor
    convenience init(repairing result: MarkdownParser.ParseResult, theme: MarkdownTheme) {
        self.init(blocks: result.documentByRepairingInlineMathPlaceholders(), rendered: result.renderedContent(theme: theme), highlightMaps: result.highlightMaps(theme: theme))
    }
}

extension MarkdownParser.ParseResult {
    func documentByRepairingInlineMathPlaceholders() -> [MarkdownBlockNode] { document.map(repair(block:)) }

    private func repairListItems(_ items: [RawListItem]) -> [RawListItem] {
        items.map { RawListItem(children: $0.children.map(repair(block:))) }
    }

    private func repair(block: MarkdownBlockNode) -> MarkdownBlockNode {
        switch block {
        case let .blockquote(children): .blockquote(children: children.map(repair(block:)))
        case let .bulletedList(isTight, items): .bulletedList(isTight: isTight, items: repairListItems(items))
        case let .numberedList(isTight, start, items): .numberedList(isTight: isTight, start: start, items: repairListItems(items))
        case let .taskList(isTight, items):
            .taskList(isTight: isTight, items: items.map { RawTaskListItem(isCompleted: $0.isCompleted, children: $0.children.map(repair(block:))) })
        case let .paragraph(content): .paragraph(content: content.map(repair(inlineNode:)))
        case let .heading(level, content): .heading(level: level, content: content.map(repair(inlineNode:)))
        case let .table(columnAlignments, rows):
            .table(columnAlignments: columnAlignments, rows: rows.map { RawTableRow(cells: $0.cells.map { RawTableCell(content: $0.content.map(repair(inlineNode:))) }) })
        case .codeBlock, .thematicBreak: block
        }
    }

    private func repair(inlineNode: MarkdownInlineNode) -> MarkdownInlineNode {
        switch inlineNode {
        case let .code(content):
            guard MarkdownParser.typeForReplacementText(content) == .math,
                  let id = MarkdownParser.identifierForReplacementText(content),
                  let index = Int(id), let latex = mathContext[index]
            else { return inlineNode }
            return .math(content: latex, replacementIdentifier: MarkdownParser.replacementText(for: .math, identifier: id))
        case let .emphasis(children): return .emphasis(children: children.map(repair(inlineNode:)))
        case let .strong(children): return .strong(children: children.map(repair(inlineNode:)))
        case let .strikethrough(children): return .strikethrough(children: children.map(repair(inlineNode:)))
        case let .link(destination, children): return .link(destination: destination, children: children.map(repair(inlineNode:)))
        case let .image(source, children): return .image(source: source, children: children.map(repair(inlineNode:)))
        default: return inlineNode
        }
    }
}
