import Foundation

#if canImport(ActivityKit) && os(iOS) && !targetEnvironment(macCatalyst)
    import ActivityKit

    protocol LiveActivityControlling: AnyObject {
        func update(state: FlowDownWidgetsAttributes.ContentState) async
        func endImmediately() async
    }

    final class ActivityKitLiveActivityController: LiveActivityControlling {
        private let activity: Activity<FlowDownWidgetsAttributes>
        init(activity: Activity<FlowDownWidgetsAttributes>) { self.activity = activity }
        func update(state: FlowDownWidgetsAttributes.ContentState) async { await activity.update(ActivityContent(state: state, staleDate: nil)) }
        func endImmediately() async { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    @MainActor
    final class LiveActivityService {
        static let shared = LiveActivityService()
        private static let authorizationInfo = ActivityAuthorizationInfo()

        private var currentActivity: (any LiveActivityControlling)?
        private var autoDismissWhenCompleted = true
        private let activityControllerFactory: (FlowDownWidgetsAttributes, FlowDownWidgetsAttributes.ContentState) throws -> any LiveActivityControlling
        private let executingSessionCountProvider: () -> Int
        private let authorizationProvider: @MainActor () -> Bool

        init(
            existingActivityProvider: @escaping () -> (any LiveActivityControlling)? = {
                Activity<FlowDownWidgetsAttributes>.activities.first.map(ActivityKitLiveActivityController.init)
            },
            activityControllerFactory: @escaping (FlowDownWidgetsAttributes, FlowDownWidgetsAttributes.ContentState) throws -> any LiveActivityControlling = { attributes, state in
                ActivityKitLiveActivityController(activity: try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: nil), pushType: nil))
            },
            executingSessionCountProvider: @escaping () -> Int = { ConversationSessionManager.shared.executingSessionsPublisher.value.count },
            authorizationProvider: @escaping @MainActor () -> Bool = { LiveActivityService.authorizationInfo.areActivitiesEnabled },
        ) {
            self.activityControllerFactory = activityControllerFactory
            self.executingSessionCountProvider = executingSessionCountProvider
            self.authorizationProvider = authorizationProvider
            currentActivity = existingActivityProvider()
        }

        func appWillEnterBackground() { autoDismissWhenCompleted = false }

        func appDidEnterForeground() {
            autoDismissWhenCompleted = true
            if executingSessionCountProvider() <= 0 { endIfNeeded() }
        }

        func update(conversationCount: Int, streamingSessionTextCount: Int) {
            guard authorizationProvider(), !(autoDismissWhenCompleted && conversationCount <= 0) else { return endIfNeeded() }
            let state = FlowDownWidgetsAttributes.ContentState(conversationCount: conversationCount, streamingSessionTextCount: streamingSessionTextCount)
            if let activity = currentActivity {
                Task { await activity.update(state: state) }
            } else {
                do { currentActivity = try activityControllerFactory(FlowDownWidgetsAttributes(), state) } catch {
                    logger.error("unable to start live activity \(error.localizedDescription)")
                }
            }
        }

        func endIfNeeded() {
            guard let activity = currentActivity else { return }
            currentActivity = nil
            Task { await activity.endImmediately() }
        }
    }
#endif
