import MarkdownView
import Storage
import UIKit

/// Something about a subscription account stopped the reply, and the person can do something about it.
struct SubscriptionNotice: Hashable {
    enum Reason: Hashable { case usageLimit, balanceOrLimit, subscriptionUnavailable, signInExpired }

    let provider: SubscriptionProvider
    let accountID: SubscriptionAccountInfo.ID
    let reason: Reason
    /// When the reply stopped.
    let date: Date

    /// Nil for every other error, and for every model that is not of a subscription.
    init?(code: String, modelID: String, date: Date = .now, accounts: [ManagedModelFile]? = nil) {
        guard let model = SubscriptionModelID(modelID) else { return nil }
        let parts = code.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let baseCode = String(parts[0])
        let codedProvider = parts.count == 2 ? SubscriptionProvider(rawValue: String(parts[1])) : nil
        let resolvedAccounts = accounts ?? (AppEnvironment.isBootstrapped ? ModelManager.shared.subscriptionAccounts() : [])
        let accountProvider = SubscriptionModels.account(of: modelID, in: resolvedAccounts)
            .flatMap { SubscriptionProvider(rawValue: $0.provider) }

        switch baseCode {
        case SubscriptionRequestFailure.usageLimitCode:
            (provider, reason) = (codedProvider ?? accountProvider ?? .chatGPT, .usageLimit)
        case SubscriptionRequestFailure.balanceOrLimitCode:
            (provider, reason) = (codedProvider ?? accountProvider ?? .openRouter, .balanceOrLimit)
        case SubscriptionRequestFailure.subscriptionUnavailableCode:
            (provider, reason) = (codedProvider ?? accountProvider ?? .openCodeGo, .subscriptionUnavailable)
        case SubscriptionRequestFailure.signInExpiredCode:
            (provider, reason) = (codedProvider ?? accountProvider ?? .chatGPT, .signInExpired)
        default:
            return nil
        }
        accountID = model.accountID
        self.date = date
    }

    var title: String {
        switch reason {
        case .usageLimit:
            String(localized: "Usage limit reached")
        case .balanceOrLimit:
            String(localized: "Balance or limit reached")
        case .subscriptionUnavailable:
            String(localized: "\(provider.title) subscription unavailable")
        case .signInExpired:
            if provider.isTokenSignIn {
                String(localized: "Your \(provider.title) authorization token is no longer valid")
            } else {
                String(localized: "Your \(provider.title) sign-in has expired")
            }
        }
    }

    var message: String {
        switch reason {
        case .usageLimit:
            switch provider {
            case .chatGPT: String(localized: "Review your plan or this app's limit in \(provider.title) settings.")
            case .kimiCode: String(localized: "Review your usage or add quota in the Kimi Code Console.")
            case .openCodeGo: String(localized: "Review your subscription usage in the OpenCode Console.")
            case .openRouter: String(localized: "Review your OpenRouter balance or this token's limit.")
            }
        case .balanceOrLimit:
            String(localized: "Review your OpenRouter balance or this token's limit.")
        case .subscriptionUnavailable:
            String(localized: "Make sure this workspace has an active \(provider.title) subscription.")
        case .signInExpired:
            if provider.isTokenSignIn {
                String(localized: "Update your authorization token to continue.")
            } else {
                String(localized: "Sign in again to continue.")
            }
        }
    }

    var action: (title: String, icon: String) {
        switch reason {
        case .usageLimit, .balanceOrLimit, .subscriptionUnavailable:
            (String(localized: "Manage Usage"), "chart.bar")
        case .signInExpired:
            if provider.isTokenSignIn {
                (String(localized: "Update Token"), "key")
            } else {
                (String(localized: "Sign In"), "person.badge.key")
            }
        }
    }

    @MainActor
    func act(from controller: UIViewController) {
        let source = SubscriptionAccountSource.shared
        switch reason {
        case .usageLimit, .balanceOrLimit, .subscriptionUnavailable:
            if let account = source.account(accountID) {
                SubscriptionAccountSource.manageUsage(of: account, from: controller)
            } else {
                SubscriptionAccountSource.manageUsage(of: provider, from: controller)
            }
        case .signInExpired:
            // The reply says so until it is asked for again.
            guard !source.isSignedIn(to: accountID, since: date) else { return Indicator.present(title: "Signed In", referencingView: controller.view) }
            if provider.isBrowserSignIn {
                Task { await source.signIn(to: provider, accountID: accountID, from: controller) }
            } else {
                let page = SubscriptionAccountController(accountID: accountID)
                if let navigation = controller.navigationController {
                    navigation.pushViewController(page, animated: true)
                } else {
                    controller.present(FadeBarNavigationController(rootViewController: page), animated: true)
                }
            }
        }
    }
}

final class SubscriptionNoticeView: MessageListRowView {
    private static let logoSize: CGFloat = 20
    private static let spacing: CGFloat = 8
    private static let buttonSpacing: CGFloat = 12

    var onAction: () -> Void = {}

    private let logoView = UIImageView().with {
        $0.tintColor = .label
        $0.contentMode = .scaleAspectFit
    }
    private let titleLabel = UILabel.chatLabel(lines: 0)
    private let messageLabel = UILabel.chatLabel(color: .secondaryLabel, lines: 0)
    private let button = BlockButton(text: "", icon: nil).with {
        $0.isAccessibilityElement = true
        $0.accessibilityTraits = .button
    }

    override func setup() {
        [logoView, titleLabel, messageLabel, button].forEach(contentView.addSubview)
        button.actionBlock = { [weak self] in self?.onAction() }
        themeDidUpdate()
    }

    func show(_ notice: SubscriptionNotice) {
        logoView.image = notice.provider.page.icon
        titleLabel.text = notice.title
        messageLabel.text = notice.message
        button.textLabel.text = notice.action.title
        button.accessibilityLabel = notice.action.title
        button.iconView.image = UIImage(systemName: notice.action.icon)
        setNeedsLayout()
    }

    override func themeDidUpdate() {
        titleLabel.textColor = theme.colors.body
        titleLabel.font = ErrorMessageView.font(from: theme.fonts.body)
        messageLabel.font = theme.fonts.footnote
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onAction = {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layOut(width: contentView.bounds.width)
    }

    @discardableResult
    private func layOut(width: CGFloat) -> CGFloat {
        let titleX = Self.logoSize + Self.spacing
        let title = titleLabel.sizeThatFits(CGSize(width: width - titleX, height: .greatestFiniteMagnitude))
        let message = messageLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let firstLine = max(Self.logoSize, ceil(titleLabel.font.lineHeight))
        let titleHeight = max(firstLine, ceil(title.height))
        let messageY = titleHeight + Self.spacing
        let buttonY = messageY + ceil(message.height) + Self.buttonSpacing
        let place = { (view: UIView, frame: CGRect) in view.frame = self.contentView.directionalFrame(frame, across: CGRect(x: 0, y: 0, width: width, height: 0)) }
        place(logoView, CGRect(x: 0, y: (firstLine - Self.logoSize) / 2, width: Self.logoSize, height: Self.logoSize))
        place(titleLabel, CGRect(x: titleX, y: 0, width: width - titleX, height: titleHeight))
        place(messageLabel, CGRect(x: 0, y: messageY, width: width, height: ceil(message.height)))
        place(button, CGRect(origin: CGPoint(x: 0, y: buttonY), size: button.intrinsicContentSize))
        return buttonY + button.intrinsicContentSize.height
    }

    private static let sizingView = SubscriptionNoticeView()

    static func height(for notice: SubscriptionNotice, theme: MarkdownTheme, width: CGFloat) -> CGFloat {
        sizingView.theme = theme
        sizingView.show(notice)
        return sizingView.layOut(width: width)
    }
}
