//
//  SpotlightSearchField.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import UIKit

/// Borderless Spotlight-style search text field that forwards arrow keys,
/// Escape, and `⌘1`–`⌘9` shortcuts to its keyboard navigation delegate before
/// the system text input claims them.
final class SpotlightSearchField: UITextField {
    weak var keyboardNavigationDelegate: KeyboardNavigationDelegate?

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []

        // Let active IME composition use arrow keys for candidate selection.
        if markedTextRange == nil {
            let upArrow = UIKeyCommand(
                input: UIKeyCommand.inputUpArrow,
                modifierFlags: [],
                action: #selector(handleKeyboardNavigationUpArrow),
            )
            upArrow.wantsPriorityOverSystemBehavior = true

            let downArrow = UIKeyCommand(
                input: UIKeyCommand.inputDownArrow,
                modifierFlags: [],
                action: #selector(handleKeyboardNavigationDownArrow),
            )
            downArrow.wantsPriorityOverSystemBehavior = true

            commands.append(contentsOf: [upArrow, downArrow])
        }

        let escape = UIKeyCommand(
            input: UIKeyCommand.inputEscape,
            modifierFlags: [],
            action: #selector(handleKeyboardNavigationEscape),
        )
        escape.wantsPriorityOverSystemBehavior = true
        commands.append(escape)

        for number in 1 ... 9 {
            let shortcut = UIKeyCommand(
                input: String(number),
                modifierFlags: [.command],
                action: #selector(handleKeyboardNavigationCommandNumber(_:)),
            )
            shortcut.wantsPriorityOverSystemBehavior = true
            commands.append(shortcut)
        }

        return commands
    }

    @objc private func handleKeyboardNavigationUpArrow() {
        keyboardNavigationDelegate?.didPressUpArrow()
    }

    @objc private func handleKeyboardNavigationDownArrow() {
        keyboardNavigationDelegate?.didPressDownArrow()
    }

    @objc private func handleKeyboardNavigationEscape() {
        keyboardNavigationDelegate?.didPressEscape()
    }

    @objc private func handleKeyboardNavigationCommandNumber(_ command: UIKeyCommand) {
        guard let input = command.input, let number = Int(input), (1 ... 9).contains(number) else {
            return
        }
        keyboardNavigationDelegate?.didPressCommandNumber(number)
    }
}
