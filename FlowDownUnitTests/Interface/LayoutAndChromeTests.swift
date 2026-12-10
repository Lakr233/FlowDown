@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import Storage
import SwiftUI
import Testing
import UIKit

@Suite(.serialized)
struct WideLayoutEdgeBlurTests {
    @Test
    func floatingChrome_neverUsesSystemScrollEdge() {
        #expect(!FloatingChrome.usesSystemScrollEdge)
    }

    #if !targetEnvironment(macCatalyst)
        @Test @MainActor
        func wideLayout_chatPage_drawsOwnEdgeBlurs_withoutSystemBarOrHairline() async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let conversation = sdb.conversationMake { $0.update(\.title, to: "Edge Blur \(UUID().uuidString.prefix(8))") }
            ConversationManager.shared.scanAll()
            defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }

            let key = MainController.sidebarCollapsedKey
            let storedCollapsed = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.set(false, forKey: key)
            defer { UserDefaults.standard.set(storedCollapsed, forKey: key) }

            let host = UIViewController()
            host.traitOverrides.horizontalSizeClass = .regular
            try withWindow(size: CGSize(width: 1194, height: 834), root: host) { _, _ in
                let main = MainController()
                main.hasScheduledWelcome = true
                host.addChild(main)
                main.view.frame = host.view.bounds
                host.view.addSubview(main.view)
                main.didMove(toParent: host)
                main.view.layoutIfNeeded()
                #expect(main.currentSidebarPresentation == .persistent && !main.isSidebarCollapsed)

                main.load(conversation.id)
                main.view.setNeedsLayout()
                main.view.layoutIfNeeded()
                let chatView = main.chatView
                chatView.layoutIfNeeded()
                let listView = try #require(chatView.currentMessageListView)
                #expect(chatView.bounds.width > 0 && chatView.bounds.width < main.view.bounds.width && listView.superview === chatView)

                let topBlur = try #require(chatView.topEdgeBlur, "the chat's own top blur is gone")
                topBlur.layoutIfNeeded()
                let button = chatView.escapeButton.convert(chatView.escapeButton.bounds, to: chatView)
                #expect(topBlur.superview === chatView && topBlur.edge == .top && !topBlur.isHidden)

                let scrollView: UIScrollView = listView.listView
                let resting = CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top)
                scrollView.contentOffset = resting
                #expect(topBlur.alpha == 0)
                scrollView.contentOffset = CGPoint(x: resting.x, y: resting.y + 100)
                #expect(topBlur.alpha == 1 && chatView.topEdgeTint?.alpha == topBlur.alpha)
                scrollView.contentOffset = resting
                #expect(topBlur.alpha == 0 && topBlur.frame.minY == 0 && topBlur.frame.minX == 0 && topBlur.frame.width == chatView.bounds.width && topBlur.frame.maxY > button.maxY)
                #expect(isDrawingBlur(topBlur) && isTransparent(topBlur.backgroundColor) && index(of: listView, in: chatView) < index(of: topBlur, in: chatView) && index(of: topBlur, in: chatView) < index(of: chatView.title, in: chatView))

                let bottomBlur = chatView.bottomEdgeBlur
                bottomBlur.layoutIfNeeded()
                let card = chatView.editor.convert(chatView.editor.shadowContainer.frame, to: chatView)
                #expect(bottomBlur.superview === chatView && bottomBlur.edge == .bottom && !bottomBlur.isHidden && bottomBlur.alpha == 1 && bottomBlur.frame.height > 0)
                #expect(abs(bottomBlur.frame.minY - (card.minY - FloatingChrome.tail)) < 0.5 && abs(bottomBlur.frame.maxY - card.midY) < 0.5 && bottomBlur.frame.width == chatView.bounds.width)
                #expect(isDrawingBlur(bottomBlur) && isTransparent(bottomBlur.backgroundColor) && index(of: listView, in: chatView) < index(of: bottomBlur, in: chatView))

                if #available(iOS 26, *) {
                    #expect(listView.listView.topEdgeEffect.isHidden && listView.listView.bottomEdgeEffect.isHidden)
                }

                let topTint = try #require(chatView.topEdgeTint)
                #expect(isTransparent(chatView.title.backgroundColor) && isTransparent(chatView.editorBackgroundView.backgroundColor))
                #expect(topTint.frame == topBlur.frame && topTint.layer.mask is CAGradientLayer && topTint.alpha(at: 0) <= CGFloat(FloatingChrome.topEdgeTintOpacity) && topTint.alpha(at: 1) < 0.0001)
                #expect(index(of: topBlur, in: chatView) < index(of: topTint, in: chatView) && index(of: topTint, in: chatView) < index(of: chatView.title, in: chatView))

                for (name, band) in [("top", CGRect(x: 0, y: 0, width: chatView.bounds.width, height: topBlur.frame.maxY)), ("input", bottomBlur.frame)] {
                    let offenders = barLikeViews(in: chatView, crossing: band, skipping: [listView, topBlur, topTint, bottomBlur])
                    #expect(offenders.isEmpty, "\(name) edge is covered by \(offenders)")
                }
                #expect(main.navigationController == nil)
            }
        }

        @MainActor
        private func isDrawingBlur(_ view: ProgressiveBlurView) -> Bool {
            let backdrops = (view.layer.sublayers ?? []).filter { NSStringFromClass(type(of: $0)).contains("BackdropLayer") }
            return !backdrops.isEmpty && backdrops.allSatisfy { !($0.filters ?? []).isEmpty }
        }

        private func isTransparent(_ color: UIColor?) -> Bool {
            guard let color else { return true }
            var alpha: CGFloat = 0
            color.getRed(nil, green: nil, blue: nil, alpha: &alpha)
            return alpha < 0.01
        }

        @MainActor
        private func index(of view: UIView, in superview: UIView) -> Int {
            var current: UIView? = view
            while let candidate = current, candidate.superview !== superview { current = candidate.superview }
            return current.flatMap { superview.subviews.firstIndex(of: $0) } ?? -1
        }

        @MainActor
        private func barLikeViews(in root: UIView, crossing band: CGRect, skipping skipped: [UIView]) -> [String] {
            var found: [String] = []
            func visit(_ view: UIView) {
                guard !view.isHidden, view.alpha > 0.01, !skipped.contains(where: { $0 === view }) else { return }
                let frame = view.convert(view.bounds, to: root)
                if view !== root, frame.width >= root.bounds.width - 1, frame.intersects(band), frame.intersection(band).height > 0,
                   view is UINavigationBar || view is UIToolbar || !isTransparent(view.backgroundColor) || (view as? UIVisualEffectView)?.effect is UIBlurEffect {
                    found.append("\(type(of: view)) \(frame)")
                }
                view.subviews.forEach(visit)
            }
            visit(root)
            return found
        }
    #endif
}

@Suite(.serialized)
struct ChatTopEdgeBandTests {
    @Test @MainActor
    func topAndBottomEdgeGeometryStylesAndTint() {
        #expect(FloatingChrome.topEdgeTail == 64 && FloatingChrome.topEdgeTintOpacity == 0.8 && FloatingChrome.topEdgeHoldAboveButtonTop == 38)
        #expect(FloatingChrome.topEdgeHeight(buttonBottom: 52) == 116 && FloatingChrome.topEdgeHeight(buttonBottom: 114) == 178 && FloatingChrome.topEdgeHeight(buttonBottom: -10) == 64)

        let proMax = FloatingChrome.topEdgeStyle(height: 178, buttonTop: 70)
        #expect(proMax.radius == 2 && proMax.frostRadius == 2 && proMax.frostOpacity == 1 && proMax.curve == .linear && abs(proMax.hold - 32.0 / 178.0) < 0.0001)
        for (buttonTop, buttonBottom) in [(CGFloat(8), CGFloat(52)), (70, 114)] {
            let height = FloatingChrome.topEdgeHeight(buttonBottom: buttonBottom)
            let style = FloatingChrome.topEdgeStyle(height: height, buttonTop: buttonTop)
            let holdTo = max(0, buttonTop - 38)
            #expect(abs(style.hold - holdTo / height) < 0.0001 && abs(style.strength(at: holdTo / height, edge: .top) - 1) < 0.0001 && abs(style.strength(at: 1, edge: .top)) < 0.0001 && abs(style.strength(at: (holdTo + height) / 2 / height, edge: .top) - 0.5) < 0.001)
        }
        #expect(FloatingChrome.topEdgeStyle(height: 116, buttonTop: 8).hold == 0 && FloatingChrome.topEdgeStyle(height: 10, buttonTop: 200).hold == 1 && FloatingChrome.topEdgeStyle(height: 0, buttonTop: 70).hold == 0)

        let shared = FloatingChrome.edgeStyle(height: 100), full = FloatingChrome.fullFadeEdgeStyle
        #expect(shared.radius == 2 && shared.frostRadius == 16 && shared.frostOpacity == 0.6 && shared.hold == 0)
        #expect(full.radius == 2 && full.frostRadius == 16 && full.frostOpacity == 0.6 && full.curve == .linear && full.hold == 0)

        let tint = EdgeTintView()
        tint.update(opacity: FloatingChrome.topEdgeTintOpacity, style: proMax)
        #expect(!tint.isHidden && !tint.isUserInteractionEnabled && abs(tint.alpha(at: 0) - 0.8) < 0.0001 && abs(tint.alpha(at: 1)) < 0.0001)
        for fraction: CGFloat in [0, 32.0 / 178.0, 0.5, 114.0 / 178.0, 0.9, 1] {
            let expected = CGFloat(proMax.frostOpacity) * proMax.strength(at: fraction, edge: .top) / CGFloat(proMax.frostOpacity) * 0.8
            #expect(abs(tint.alpha(at: fraction) - expected) < 0.0001)
        }
        tint.update(opacity: 0, style: proMax)
        #expect(tint.isHidden)
    }

    #if !targetEnvironment(macCatalyst)
        @Test @MainActor
        func chatView_topEdge_holdsTo38AboveButtonTop_withTintOver() async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            for safeAreaTop: CGFloat in [0, 62] {
                let controller = UIViewController()
                controller.additionalSafeAreaInsets = UIEdgeInsets(top: safeAreaTop, left: 0, bottom: 0, right: 0)
                try withWindow(size: CGSize(width: 402, height: 874), root: controller) { _, _ in
                    let chatView = ChatView()
                    chatView.frame = controller.view.bounds
                    controller.view.addSubview(chatView)
                    chatView.layoutIfNeeded()
                    let blur = try #require(chatView.topEdgeBlur), tint = try #require(chatView.topEdgeTint)
                    let button = chatView.escapeButton.convert(chatView.escapeButton.bounds, to: chatView)
                    let holdTo = max(0, button.minY - FloatingChrome.topEdgeHoldAboveButtonTop)

                    #expect(blur.frame.minY == 0 && abs(blur.frame.maxY - button.maxY - FloatingChrome.topEdgeTail) < 0.001 && abs(blur.style.hold - holdTo / blur.frame.height) < 0.0001 && blur.style == FloatingChrome.topEdgeStyle(height: blur.frame.height, buttonTop: button.minY))
                    #expect(tint.superview === chatView && tint.frame == blur.frame && tint.style == blur.style && tint.opacity == FloatingChrome.topEdgeTintOpacity && !tint.isHidden)
                    let (bi, ti, hi) = try (#require(chatView.subviews.firstIndex(of: blur)), #require(chatView.subviews.firstIndex(of: tint)), #require(chatView.subviews.firstIndex(of: chatView.title)))
                    #expect(bi < ti && ti < hi)
                }
            }
        }
    #endif
}

struct BottomRowInsetTests {
    #if !targetEnvironment(macCatalyst)
        @Test(arguments: [
            (34, 10, 0, 21), (34, 20, 0, 21), (20, 10, 0, 21), (21, 10, 0, 21),
            (0, 10, 0, 10), (0, 20, 0, 20), (34, 30, 0, 30), (13, 10, 21, 10), (30, 10, 4, 17),
        ] as [(CGFloat, CGFloat, CGFloat, CGFloat)])
        func bottomRowInset_matrix(row: (safeAreaBottom: CGFloat, margin: CGFloat, raisedBy: CGFloat, expected: CGFloat)) {
            #expect(FloatingChrome.homeIndicatorZone + FloatingChrome.homeIndicatorClearance == 21)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: row.safeAreaBottom, margin: row.margin, raisedBy: row.raisedBy) == row.expected)
        }
    #endif
}
