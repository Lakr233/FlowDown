@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct ChatViewTests {
    @Test
    @MainActor
    func prepareForReuse_executingConversation_keepsListViewInHierarchy() async throws {
        try await withTwoConversations { first, second in
            let controller = UIViewController()
            let chatView = ChatView()
            chatView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            controller.view.addSubview(chatView)

            chatView.use(conversation: first)
            let firstListView = try #require(chatView.currentMessageListView)
            #expect(firstListView.superview === chatView)

            ConversationSessionManager.shared.markSessionExecuting(first)
            defer { ConversationSessionManager.shared.markSessionCompleted(first) }

            // The sidebar selection path: MainController.load runs prepareForReuse before use.
            chatView.prepareForReuse()
            chatView.use(conversation: second)

            // The running stream anchors tool confirmations to this view, so it
            // must still resolve a view controller through the responder chain.
            #expect(firstListView.superview === chatView)
            #expect(firstListView.isHidden)
            #expect(owningViewController(of: firstListView) === controller)

            chatView.prepareForReuse()
            chatView.use(conversation: first)

            #expect(chatView.currentMessageListView === firstListView)
            #expect(firstListView.superview === chatView)
            #expect(!firstListView.isHidden)
        }
    }

    #if !targetEnvironment(macCatalyst)
        @Test
        @MainActor
        func pullHintLayout_asymmetricRightSafeArea_centersWithinSafeArea() {
            var measuredMaxWidth: CGFloat = 0
            let layout = ChatView.pullHintLayout(
                bounds: CGRect(x: 0, y: 0, width: 466, height: 678),
                safeAreaInsets: UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 54),
                titleBottom: 60,
                listTopInset: 76,
                overscroll: 60,
                fittingSize: { maxWidth in
                    measuredMaxWidth = maxWidth
                    return CGSize(width: 180, height: 18)
                },
            )

            // Safe area is [0, 412] -> center X is 206, max label width is 412 - 40 = 372.
            #expect(measuredMaxWidth == 372)
            #expect(layout.center.x == 206)
            #expect(layout.size == CGSize(width: 180, height: 18))
            #expect(layout.alpha == 1)
        }

        @Test
        @MainActor
        func pullHintLayout_asymmetricLeftSafeArea_centersWithinSafeArea() {
            let layout = ChatView.pullHintLayout(
                bounds: CGRect(x: 0, y: 0, width: 466, height: 678),
                safeAreaInsets: UIEdgeInsets(top: 0, left: 54, bottom: 34, right: 0),
                titleBottom: 60,
                listTopInset: 76,
                overscroll: 60,
                fittingSize: { _ in CGSize(width: 180, height: 18) },
            )

            // Safe area is [54, 466] -> width 412, center X is 54 + 206 = 260.
            #expect(layout.center.x == 260)
        }

        @Test
        @MainActor
        func pullHintLayout_landscapeSideInsets_clampsLongLabelToSafeWidth() {
            var measuredMaxWidth: CGFloat = 0
            let layout = ChatView.pullHintLayout(
                bounds: CGRect(x: 0, y: 0, width: 852, height: 393),
                safeAreaInsets: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
                titleBottom: 56,
                listTopInset: 72,
                overscroll: 60,
                fittingSize: { maxWidth in
                    measuredMaxWidth = maxWidth
                    return CGSize(width: 900, height: 18)
                },
            )

            // Safe width is 852 - 118 = 734; max label width is 734 - 40 = 694.
            #expect(measuredMaxWidth == 694)
            #expect(layout.size.width == 694)
            #expect(layout.center.x == 426)
        }

        @Test
        @MainActor
        func pullHintLabel_followsSafeAreaChangesWhileVisible() {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 466, height: 678))
            let controller = UIViewController()
            window.rootViewController = controller
            window.makeKeyAndVisible()

            let chatView = ChatView()
            chatView.frame = controller.view.bounds
            chatView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            controller.view.addSubview(chatView)

            controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 54)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()

            chatView.updatePullHint(.init(hint: .pull, overscroll: 50, crossedThreshold: false))
            let expectedRightBarCenterX = chatView.title.backgroundContainer.frame.midX
            #expect(abs(chatView.pullHintLabel.center.x - expectedRightBarCenterX) < 0.5)

            // Flip the vertical bar to the opposite side while the hint is visible.
            controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 54, bottom: 0, right: 0)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()

            let expectedLeftBarCenterX = chatView.title.backgroundContainer.frame.midX
            #expect(expectedLeftBarCenterX != expectedRightBarCenterX)
            #expect(abs(chatView.pullHintLabel.center.x - expectedLeftBarCenterX) < 0.5)
        }

        @Test
        func indicatorSafeHorizontalCenterX_respectsAsymmetricSideInsets() {
            let rightBar = Indicator.safeHorizontalCenterX(
                bounds: CGRect(x: 0, y: 0, width: 466, height: 678),
                safeAreaInsets: UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 54),
            )
            #expect(rightBar == 206)

            let leftBar = Indicator.safeHorizontalCenterX(
                bounds: CGRect(x: 0, y: 0, width: 466, height: 678),
                safeAreaInsets: UIEdgeInsets(top: 0, left: 54, bottom: 34, right: 0),
            )
            #expect(leftBar == 260)

            let landscape = Indicator.safeHorizontalCenterX(
                bounds: CGRect(x: 0, y: 0, width: 852, height: 393),
                safeAreaInsets: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
            )
            #expect(landscape == 426)
        }
    #endif

    @MainActor
    private func withTwoConversations(
        _ body: @MainActor (Conversation.ID, Conversation.ID) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let first = sdb.conversationMake { conversation in
            conversation.update(\.title, to: "Chat View A \(UUID().uuidString.prefix(8))")
        }
        let second = sdb.conversationMake { conversation in
            conversation.update(\.title, to: "Chat View B \(UUID().uuidString.prefix(8))")
        }
        // ChatView drops list views of conversations the manager does not list.
        ConversationManager.shared.scanAll()

        defer {
            ConversationManager.shared.deleteConversation(identifier: first.id)
            ConversationManager.shared.deleteConversation(identifier: second.id)
        }
        try await body(first.id, second.id)
    }

    @MainActor
    private func owningViewController(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController {
                return controller
            }
            responder = current.next
        }
        return nil
    }
}
