import ColorfulX
import UIKit

final class ColorfulShadowView: UIView {
    enum Mode: Equatable { case idle, appleIntelligence }

    struct Geometry: Equatable {
        var innerRect: CGRect
        var cornerRadius: CGFloat
        var blur: CGFloat
    }

    private static let maskRegenerationInterval: CFTimeInterval = 0.1
    private let gradientView: AnimatedMulticolorGradientView
    private let maskLayer = CALayer()
    private var geometry = Geometry(innerRect: .zero, cornerRadius: 0, blur: 0) {
        didSet {
            guard geometry != oldValue else { return }
            needsMaskUpdate = true
            setNeedsLayout()
        }
    }

    private var needsMaskUpdate = true
    private var lastBoundsSize: CGSize = .zero
    private var lastMaskRegeneration: CFTimeInterval = 0
    private var hasDeferredMaskUpdate = false
    private var stopTask: Task<Void, Never>?
    private var timer: Timer?

    var mode: Mode = .idle { didSet { applyCurrentMode() } }

    init() {
        let director = SpeckleAnimationRoundedRectangleDirector(
            inset: -0.2, cornerRadius: 1, direction: .clockwise, movementRate: 0.05, positionResponseRate: 100,
        )
        gradientView = AnimatedMulticolorGradientView(animationDirector: director)
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        gradientView.backgroundColor = .clear
        gradientView.transitionSpeed = 16
        gradientView.noise = 0
        gradientView.bias /= 1000
        gradientView.speed = 1
        gradientView.frameLimit = 30
        addSubview(gradientView)
        maskLayer.contentsScale = layer.contentsScale
        gradientView.layer.mask = maskLayer
        applyCurrentMode()

        #if targetEnvironment(macCatalyst)
            let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.mode != .idle else { return }
                    self.setNeedsLayout()
                    self.layoutIfNeeded()
                    self.applyCurrentMode()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        #endif
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    deinit {
        stopTask?.cancel()
        timer?.invalidate()
    }

    func updateGeometry(_ geometry: Geometry) { self.geometry = geometry }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradientView.frame = bounds
        guard needsMaskUpdate || lastBoundsSize != bounds.size else { return }
        maskLayer.frame = bounds
        let now = CACurrentMediaTime()
        guard now - lastMaskRegeneration >= Self.maskRegenerationInterval else {
            guard !hasDeferredMaskUpdate else { return }
            hasDeferredMaskUpdate = true
            DispatchQueue.main.asyncAfter(deadline: .now() + max(Self.maskRegenerationInterval - (now - lastMaskRegeneration), 0.016)) { [weak self] in
                guard let self else { return }
                hasDeferredMaskUpdate = false
                needsMaskUpdate = true
                setNeedsLayout()
            }
            return
        }
        lastMaskRegeneration = now
        regenerateMask()
        lastBoundsSize = bounds.size
    }

    private func regenerateMask() {
        guard bounds.width > 0, bounds.height > 0, geometry.innerRect.width > 0, geometry.innerRect.height > 0 else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let path = UIBezierPath(roundedRect: geometry.innerRect, cornerRadius: geometry.cornerRadius).cgPath
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
            let cg = context.cgContext
            cg.saveGState()
            cg.setShadow(offset: .zero, blur: geometry.blur, color: UIColor.white.cgColor)
            cg.setFillColor(UIColor.white.cgColor)
            cg.addPath(path)
            cg.fillPath()
            cg.restoreGState()
            cg.setBlendMode(.clear)
            cg.addPath(path)
            cg.fillPath()
        }
        maskLayer.contentsScale = scale
        maskLayer.frame = bounds
        maskLayer.contents = image.cgImage
        needsMaskUpdate = false
    }

    private func applyCurrentMode() {
        stopTask?.cancel()
        stopTask = nil
        switch mode {
        case .idle:
            gradientView.setColors([UIColor(white: 0.0, alpha: 0.10)], animated: true, repeats: true)
            stopTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { self?.gradientView.speed = 0 }
            }
        case .appleIntelligence:
            gradientView.setColors(ColorfulPreset.appleIntelligence.colors, animated: true, repeats: true)
            gradientView.speed = 1
        }
    }
}
