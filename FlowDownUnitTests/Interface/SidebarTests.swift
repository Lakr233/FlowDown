@preconcurrency @testable import FlowDown
import Foundation
import Testing
import UIKit

private final class StubPanGestureRecognizer: UIPanGestureRecognizer {
    var stubLocation: CGPoint = .zero
    var stubState: UIGestureRecognizer.State = .possible
    override var state: UIGestureRecognizer.State {
        get { stubState }
        set { stubState = newValue }
    }
    override func location(in _: UIView?) -> CGPoint { stubLocation }
}

@Suite(.serialized)
@MainActor
struct SidebarTests {
    @Test(arguments: [
        (.compact, CGSize(width: 320, height: 1024), false), (.regular, CGSize(width: 1180, height: 820), true),
        (.regular, CGSize(width: 820, height: 1180), true), (.regular, CGSize(width: 744, height: 1133), false),
        (.regular, CGSize(width: 480, height: 320), false), (.compact, CGSize(width: 852, height: 393), false),
        (.unspecified, CGSize(width: 1180, height: 820), false), (.regular, CGSize(width: 871, height: 669), true),
        (.regular, CGSize(width: 669, height: 871), false),
    ] as [(UIUserInterfaceSizeClass, CGSize, Bool)])
    func sidebarPersistence_matrix(row: (sizeClass: UIUserInterfaceSizeClass, size: CGSize, expected: Bool)) {
        #expect(MainController.allowsSidebarPersistence(horizontalSizeClass: row.sizeClass, size: row.size) == row.expected)
    }

    @Test
    func sidebarDrawerWidthAndFoldSplit() {
        for width: CGFloat in [320, 440, 386] { #expect(MainController.usesDrawerLayout(width: width)) }
        for width: CGFloat in [871, 669] { #expect(!MainController.usesDrawerLayout(width: width)) }

        #expect(MainController.sidebarSplit(fold: CGRect(x: 475.5, y: 0, width: 0, height: 669), sidebarMinX: 20, minimumWidth: 200, maximumWidth: 512) == .init(sidebarWidth: 435.5, chatSpacing: 20))
        let wide = MainController.sidebarSplit(fold: CGRect(x: 470, y: 0, width: 12, height: 669), sidebarMinX: 54, minimumWidth: 200, maximumWidth: 512)
        #expect(wide?.sidebarWidth == 396 && wide.map { 54 + $0.sidebarWidth + $0.chatSpacing } == 482)
        for foldX: CGFloat in [150, 800] {
            #expect(MainController.sidebarSplit(fold: CGRect(x: foldX, y: 0, width: 0, height: 669), sidebarMinX: 20, minimumWidth: 200, maximumWidth: 512) == nil)
        }
    }

    @Test
    func dragger_tracksPointerAcrossMinMaxLimitsCollapseAndStoredWidth() {
        func makeDragger(hosted: Bool = true) -> (SidebarDraggerView, StubPanGestureRecognizer) {
            let dragger = SidebarDraggerView()
            if hosted { UIView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800)).addSubview(dragger) }
            return (dragger, StubPanGestureRecognizer())
        }
        func drag(_ d: SidebarDraggerView, _ g: StubPanGestureRecognizer, to x: CGFloat, state: UIGestureRecognizer.State? = nil) {
            if let state { g.stubState = state }
            g.stubLocation = CGPoint(x: x, y: 100)
            d.handleDrag(g)
        }

        let (d1, g1) = makeDragger()
        d1.currentValue = 300
        drag(d1, g1, to: 500, state: .began)
        for (x, expected) in [(340, d1.allowedMinimalValue), (300, d1.allowedMinimalValue), (450, 250), (500, 300)] as [(CGFloat, Int)] {
            drag(d1, g1, to: x, state: .changed)
            #expect(d1.currentValue == expected)
        }

        let (d2, g2) = makeDragger()
        d2.currentValue = 300
        var didSuggestCollapse = false
        d2.onSuggestCollapse = {
            didSuggestCollapse = true
            return true
        }
        drag(d2, g2, to: 500, state: .began)
        g2.stubState = .changed
        for x in stride(from: CGFloat(480), through: 200, by: -20) { drag(d2, g2, to: x) }
        #expect(didSuggestCollapse)

        let (d3, g3) = makeDragger()
        d3.currentValue = 300
        d3.layoutMaximalValue = 360
        drag(d3, g3, to: 500, state: .began)
        for (x, expected) in [(700, 360), (680, 360), (540, 340)] as [(CGFloat, Int)] {
            drag(d3, g3, to: x, state: .changed)
            #expect(d3.currentValue == expected)
        }

        withUserDefaultsKey("SidebarWidth") { defaults in
            let (d4, g4) = makeDragger()
            d4.currentValue = 300
            defaults.set(-1, forKey: "SidebarWidth")
            drag(d4, g4, to: 500, state: .began)
            drag(d4, g4, to: 540, state: .changed)
            drag(d4, g4, to: 560)
            #expect(defaults.integer(forKey: "SidebarWidth") == -1)
            drag(d4, g4, to: 560, state: .ended)
            #expect(defaults.integer(forKey: "SidebarWidth") == d4.currentValue)

            let (d5, g5) = makeDragger(hosted: false)
            d5.currentValue = 500
            d5.layoutMaximalValue = 400
            drag(d5, g5, to: 500, state: .began)
            #expect(d5.currentValue == 400)
            drag(d5, g5, to: 450, state: .changed)
            #expect(d5.currentValue == 350)
            drag(d5, g5, to: 400)
            #expect(d5.currentValue == 300)
        }
    }

    @Test
    func dragger_handlerHasSquareFullHeightEdges() {
        let dragger = SidebarDraggerView()
        dragger.frame = CGRect(x: 0, y: 0, width: SidebarDraggerView.interactiveWidth, height: 800)
        dragger.layoutIfNeeded()
        #expect(dragger.handlerView.layer.cornerRadius == 0)
        #expect(dragger.handlerView.frame.minY == 0)
        #expect(dragger.handlerView.frame.maxY == 800)
        #expect(dragger.handlerView.frame.width == 4)
    }
}
