@preconcurrency @testable import FlowDown
import Foundation
import SwiftUI
import Testing
import UIKit

@Suite(.serialized)
struct ChatTopEdgeBandTests {
    @Test
    func topEdgeHeight_endsTailPastButtonBottom() {
        // iPhone Duo closed (buttons 8–52) and a notched phone (70–114): the
        // fade runs 24 pt past the buttons' bottom, whatever the safe area.
        #expect(FloatingChrome.topEdgeTail == 24)
        #expect(FloatingChrome.topEdgeHeight(buttonBottom: 52) == 76)
        #expect(FloatingChrome.topEdgeHeight(buttonBottom: 114) == 138)
    }

    @Test
    func topEdgeHeight_neverStartsBelowTheScreenTop() {
        #expect(FloatingChrome.topEdgeHeight(buttonBottom: -10) == 24)
    }

    @Test
    func topEdgeStyle_usesTheChatTopNumbers() {
        let style = FloatingChrome.topEdgeStyle(height: 76, buttonBottom: 52)
        #expect(style.radius == 1)
        #expect(style.frostRadius == 24)
        #expect(style.frostOpacity == 0.8)
        #expect(style.curve == .linear)
        #expect(FloatingChrome.topEdgeTintOpacity == 0.25)
    }

    @Test
    func topEdgeStyle_holdsFullStrengthToButtonBottom_thenFadesLinearly() {
        for (buttonTop, buttonBottom) in [(CGFloat(8), CGFloat(52)), (70, 114)] {
            let height = FloatingChrome.topEdgeHeight(buttonBottom: buttonBottom)
            let style = FloatingChrome.topEdgeStyle(height: height, buttonBottom: buttonBottom)
            #expect(abs(style.hold - buttonBottom / height) < 0.0001)
            // Full strength over the whole buttons, nothing at the band's end.
            #expect(abs(style.strength(at: buttonTop / height, edge: .top) - 1) < 0.0001)
            #expect(abs(style.strength(at: buttonBottom / height, edge: .top) - 1) < 0.0001)
            #expect(abs(style.strength(at: 1, edge: .top)) < 0.0001)
            // A straight line over the 24 pt tail: half way, half strength.
            let midTail = (buttonBottom + FloatingChrome.topEdgeTail / 2) / height
            #expect(abs(style.strength(at: midTail, edge: .top) - 0.5) < 0.001)
        }
    }

    @Test
    func topEdgeStyle_zeroHeight_doesNotHold() {
        #expect(FloatingChrome.topEdgeStyle(height: 0, buttonBottom: 52).hold == 0)
    }

    @Test
    func topEdgeStyle_leavesTheSharedEdgeNumbersAlone() {
        let shared = FloatingChrome.edgeStyle(height: 100)
        #expect(shared.radius == 2)
        #expect(shared.frostRadius == 16)
        #expect(shared.frostOpacity == 0.6)
        #expect(shared.hold == 0)
    }

    @Test
    @MainActor
    func edgeTint_fadesWithTheFrost() {
        let style = FloatingChrome.topEdgeStyle(height: 138, buttonBottom: 114)
        let tint = EdgeTintView()
        tint.update(opacity: FloatingChrome.topEdgeTintOpacity, style: style)
        #expect(!tint.isHidden)
        #expect(tint.isUserInteractionEnabled == false)
        for fraction: CGFloat in [0, 0.5, 114.0 / 138.0, 0.9, 1] {
            let frost = CGFloat(style.frostOpacity) * style.strength(at: fraction, edge: .top)
            let expected = frost / CGFloat(style.frostOpacity) * 0.25
            #expect(abs(tint.alpha(at: fraction) - expected) < 0.0001)
        }
        #expect(abs(tint.alpha(at: 0) - 0.25) < 0.0001)
        #expect(abs(tint.alpha(at: 1)) < 0.0001)

        tint.update(opacity: 0, style: style)
        #expect(tint.isHidden)
    }

    @Test
    func bottomEdgeStyle_sharesTheEdgeNumbers() {
        let style = FloatingChrome.fullFadeEdgeStyle
        #expect(style.radius == 2)
        #expect(style.frostRadius == 16)
        #expect(style.frostOpacity == 0.6)
        #expect(style.curve == .linear)
        #expect(style.hold == 0)
    }

    #if !targetEnvironment(macCatalyst)
        @Test
        @MainActor
        func chatView_topEdge_holdsToButtonBottom_withTintOver() async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            for safeAreaTop: CGFloat in [0, 62] {
                let controller = UIViewController()
                controller.additionalSafeAreaInsets = UIEdgeInsets(top: safeAreaTop, left: 0, bottom: 0, right: 0)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
                window.rootViewController = controller
                window.isHidden = false
                defer { window.isHidden = true }

                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                controller.view.addSubview(chatView)
                chatView.layoutIfNeeded()

                let blur = try #require(chatView.topEdgeBlur)
                let tint = try #require(chatView.topEdgeTint)
                let button = chatView.escapeButton.convert(chatView.escapeButton.bounds, to: chatView)

                #expect(blur.frame.minY == 0)
                #expect(abs(blur.frame.maxY - button.maxY - FloatingChrome.topEdgeTail) < 0.001)
                #expect(abs(blur.style.hold - button.maxY / blur.frame.height) < 0.0001)
                #expect(blur.style == FloatingChrome.topEdgeStyle(height: blur.frame.height, buttonBottom: button.maxY))

                // The tint stands over the blur, in its frame and with its
                // fade, under the header controls.
                #expect(tint.superview === chatView)
                #expect(tint.frame == blur.frame)
                #expect(tint.style == blur.style)
                #expect(tint.opacity == FloatingChrome.topEdgeTintOpacity)
                #expect(!tint.isHidden)
                let subviews = chatView.subviews
                let blurIndex = try #require(subviews.firstIndex(of: blur))
                let tintIndex = try #require(subviews.firstIndex(of: tint))
                let titleIndex = try #require(subviews.firstIndex(of: chatView.title))
                #expect(blurIndex < tintIndex)
                #expect(tintIndex < titleIndex)
            }
        }
    #endif
}
