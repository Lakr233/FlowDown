import Combine
import SnapKit
import UIKit

class SidebarDraggerView: UIView {
    static let interactiveWidth: CGFloat = 16

    let allowedMinimalValue = 200
    let initialValue = 256
    let allowedMaximalValue = 512
    var layoutMaximalValue: Int = .max
    private var upperBound: Int { min(allowedMaximalValue, layoutMaximalValue) }
    private let expandThreshold: CGFloat = 24

    @Published var currentValue: Int {
        didSet {
            let clamped = min(max(currentValue, allowedMinimalValue), allowedMaximalValue)
            if currentValue != clamped { currentValue = clamped }
            // Defer UserDefaults writes until drag end to avoid stalling live frames.
            if isDragging { needsWidthPersist = true } else { persistWidth() }
        }
    }

    var onSuggestCollapse: () -> Bool = { false }
    var onSuggestExpand: () -> Bool = { false }
    var isCollapsed = false { didSet { if oldValue != isCollapsed { hideDragger() } } }
    private(set) var isDragging = false

    let handlerView = UIView().with {
        $0.backgroundColor = .label.withAlphaComponent(0.5)
        $0.clipsToBounds = true
        $0.layer.cornerRadius = 2
        $0.layer.cornerCurve = .continuous
        $0.alpha = 0
    }

    private var needsWidthPersist = false
    private var isHandlerVisible = false
    private var gestureBeginValue = 0
    private var gestureBeginLocation: CGFloat = 0
    private var lastExpandRequest: Date = .distantPast
    private var dragReferenceSpace: UIView { superview ?? self }

    init() {
        currentValue = min(max(UserDefaults.standard.integer(forKey: "SidebarWidth"), allowedMinimalValue), allowedMaximalValue)
        super.init(frame: .zero)
        backgroundColor = .background.withAlphaComponent(0.001)
        isUserInteractionEnabled = true
        addSubview(handlerView)
        handlerView.snp.makeConstraints { make in
            make.width.equalTo(4)
            make.top.bottom.centerX.equalToSuperview()
        }
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:))))
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:))).with {
            $0.minimumNumberOfTouches = 1
            $0.maximumNumberOfTouches = 1
        })
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleClick(_:))))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleDoubleClickReset(_:))).with {
            $0.numberOfTapsRequired = 2
        })
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private func persistWidth() {
        needsWidthPersist = false
        UserDefaults.standard.set(currentValue, forKey: "SidebarWidth")
    }

    private func setHandlerVisible(_ visible: Bool) {
        guard isHandlerVisible != visible else { return }
        isHandlerVisible = visible
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.handlerView.alpha = visible ? 1 : 0
        }
    }

    func showDragger() { setHandlerVisible(true) }
    func hideDragger() { setHandlerVisible(false) }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        switch gesture.state {
        case .began, .changed: showDragger()
        default: if !isDragging { hideDragger() }
        }
    }

    @objc func handleDrag(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: dragReferenceSpace).x
        switch gesture.state {
        case .began:
            gestureBeginValue = min(currentValue, upperBound)
            gestureBeginLocation = location
            isDragging = true
            fallthrough
        case .changed:
            showDragger()
            if isCollapsed {
                if location - gestureBeginLocation > expandThreshold, requestExpand() { finishDrag(cancelling: gesture) }
                return
            }
            let pointerValue = gestureBeginValue + Int(location - gestureBeginLocation)
            if pointerValue < allowedMinimalValue / 2, onSuggestCollapse() {
                finishDrag(cancelling: gesture)
                return
            }
            currentValue = min(max(pointerValue, allowedMinimalValue), upperBound)
        default:
            finishDrag()
        }
    }

    private func finishDrag(cancelling gesture: UIPanGestureRecognizer? = nil) {
        isDragging = false
        if needsWidthPersist { persistWidth() }
        if let gesture {
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
        hideDragger()
    }

    private func requestExpand() -> Bool {
        guard onSuggestExpand() else { return false }
        lastExpandRequest = .init()
        return true
    }

    @objc func handleClick(_ gesture: UITapGestureRecognizer) {
        if gesture.state == .ended, isCollapsed { _ = requestExpand() }
    }

    @objc func handleDoubleClickReset(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, Date().timeIntervalSince(lastExpandRequest) > 0.5 else { return }
        if isCollapsed { _ = requestExpand() } else { currentValue = initialValue }
    }
}
