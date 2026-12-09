//
//  KeyboardNavigationDelegate.swift
//  FlowDown
//
//  Created by 秋星桥 on 7/9/25.
//

import Foundation

@MainActor
protocol KeyboardNavigationDelegate: AnyObject {
    func didPressUpArrow()
    func didPressDownArrow()
    func didPressEscape()
    func didPressCommandNumber(_ number: Int)
}
