import SnapKit
import Storage
import UIKit

class ConversationCaptureView: UIView {
    enum LayoutPreset: CGFloat, CaseIterable {
        case small = 350, medium = 750, large = 1500

        var displayName: String {
            let base: String = switch self {
            case .small: String(localized: "Small")
            case .medium: String(localized: "Medium")
            case .large: String(localized: "Large")
            }
            return "\(base) (\(Int(rawValue))pt)"
        }
    }

    let layoutWidth: CGFloat
    let titleBar = ChatView.TitleBar()
    let listView = MessageListView()
    let appLabel = UILabel()
    private var listHeightConstraint: Constraint?

    init(session: ConversationSession, preset: LayoutPreset) {
        layoutWidth = preset.rawValue
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = true
        isUserInteractionEnabled = false
        overrideUserInterfaceStyle = .light
        backgroundColor = .white

        titleBar.with {
            $0.textLabel.textColor = .label
            $0.setDecorativeBackgroundHidden(true)
            $0.backgroundColor = .white
            $0.icon.alpha = 1
            $0.use(identifier: session.id)
        }
        listView.with {
            $0.session = session
            $0.backgroundColor = .white
        }
        let sepB = SeparatorView()
        let avatarView = UIImageView(image: .avatar).with {
            $0.contentMode = .scaleAspectFit
            $0.layerCornerRadius = 6
            $0.layer.cornerCurve = .continuous
        }
        appLabel.with {
            $0.font = UIFont.rounded(ofSize: 12).bold
            $0.textColor = .label
            $0.text = "FlowDown.AI"
            $0.textAlignment = .center
        }
        [titleBar, listView, sepB, avatarView, appLabel].forEach(addSubview)

        titleBar.snp.makeConstraints { $0.left.right.top.equalToSuperview() }
        listView.snp.makeConstraints { make in
            make.top.equalTo(titleBar.snp.bottom).offset(12)
            make.width.equalTo(layoutWidth)
            make.left.right.equalToSuperview()
            listHeightConstraint = make.height.equalTo(5000).priority(.required).constraint
        }
        sepB.snp.makeConstraints { make in
            make.left.right.equalToSuperview()
            make.bottom.equalTo(listView)
            make.height.equalTo(1)
        }
        avatarView.snp.makeConstraints { make in
            make.width.height.equalTo(24)
            make.top.equalTo(sepB.snp.bottom).offset(16)
            make.centerX.equalToSuperview()
        }
        appLabel.snp.makeConstraints { make in
            make.top.equalTo(avatarView.snp.bottom).offset(8)
            make.bottom.equalToSuperview().offset(-16)
            make.left.right.equalToSuperview()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    func capture(controller: UIViewController, _ completion: @escaping (UIImage?) -> Void) {
        assert(Thread.isMainThread)
        controller.view.addSubview(self)
        snp.remakeConstraints { make in
            make.top.equalTo(controller.view)
            make.left.equalTo(controller.view.snp.right)
            make.width.equalTo(layoutWidth).priority(.required)
            make.height.equalTo(5000).priority(.required)
        }
        controller.view.layoutIfNeeded()
        layoutIfNeeded()
        forceLightAppearanceRefresh()
        listView.updateList()

        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller else {
                completion(nil)
                return
            }
            var previous: CGFloat = -1
            var stableHeight: CGFloat = 0
            for _ in 0 ... 20 {
                setNeedsLayout()
                layoutIfNeeded()
                listView.layoutIfNeeded()
                let height = max(listView.contentSize.height, 0)
                listHeightConstraint?.update(offset: height)
                stableHeight = height
                layoutIfNeeded()
                if previous >= 0, abs(height - previous) < 0.5 { break }
                previous = height
                try? await Task.sleep(for: .milliseconds(100))
            }

            let fit = CGSize(width: layoutWidth, height: UIView.layoutFittingCompressedSize.height)
            titleBar.layoutIfNeeded()
            appLabel.layoutIfNeeded()
            // 12 (top) + 1 (sep) + 16 (below sep) + 24 (avatar) + 8 (below avatar) + 16 (bottom)
            let finalHeight = max(1, ceil(titleBar.systemLayoutSizeFitting(fit).height + stableHeight + appLabel.systemLayoutSizeFitting(fit).height + 77))
            snp.updateConstraints { $0.height.equalTo(finalHeight).priority(.required) }
            controller.view.layoutIfNeeded()
            layoutIfNeeded()

            try? await Task.sleep(for: .seconds(1))
            let finalSize = CGSize(width: layoutWidth, height: finalHeight)
            let format = UIGraphicsImageRendererFormat.default().with {
                $0.scale = UIScreen.main.scale
                $0.opaque = true
            }
            let image = UIGraphicsImageRenderer(size: finalSize, format: format).image { context in
                context.cgContext.setFillColor(UIColor.white.cgColor)
                context.cgContext.fill(CGRect(origin: .zero, size: finalSize))
                self.layer.render(in: context.cgContext)
            }
            completion(image)
            try? await Task.sleep(for: .seconds(1))
            removeFromSuperview()
        }
    }

    private func forceLightAppearanceRefresh() {
        var stack: [UIView] = [self]
        while let view = stack.popLast() {
            stack.append(contentsOf: view.subviews)
            if let label = view as? AnimatedTextLabel {
                label.textColor = label.textColor.resolvedColor(with: traitCollection)
            } else if let label = view as? UILabel {
                label.textColor = label.textColor.resolvedColor(with: traitCollection)
            }
        }
    }
}
