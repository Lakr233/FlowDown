import Foundation

enum MenuSurface: String, CaseIterable, Hashable, Sendable {
    case contextMenu
    case barButton
    case leadingSwipe
    case trailingSwipe
    case menuBar
    case voiceOver
}
