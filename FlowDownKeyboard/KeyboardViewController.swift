import UIKit

/// Entry point for the `FlowDownKeyboard` iOS custom voice keyboard extension.
/// Inherits all self-sizing (`allowsSelfSizing = true`), strict height locking (`272 pt` / `216 pt`),
/// and safe weak proxy wiring from `FlowDownKeyboardInputViewController`.
@MainActor
final class KeyboardViewController: FlowDownKeyboardInputViewController {}
