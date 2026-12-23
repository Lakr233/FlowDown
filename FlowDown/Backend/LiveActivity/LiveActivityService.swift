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
        private let updateInterval: TimeInterval
        /// The state sent last, and when (since the start of the device: its clock can be set back); the newest one not
        /// sent yet, and the task that sends it.
        private var sent: (state: FlowDownWidgetsAttributes.ContentState, uptime: TimeInterval)?
        private var waiting: FlowDownWidgetsAttributes.ContentState?
        private var nextUpdate: Task<Void, Never>?
        /// The update being sent: the next one waits for it, so the newest state arrives last.
        private var sending: Task<Void, Never>?

        init(
            existingActivityProvider: @escaping () -> (any LiveActivityControlling)? = {
                Activity<FlowDownWidgetsAttributes>.activities.first.map(ActivityKitLiveActivityController.init)
            },
            activityControllerFactory: @escaping (FlowDownWidgetsAttributes, FlowDownWidgetsAttributes.ContentState) throws -> any LiveActivityControlling = { attributes, state in
                ActivityKitLiveActivityController(activity: try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: nil), pushType: nil))
            },
            executingSessionCountProvider: @escaping () -> Int = { ConversationSessionManager.shared.executingSessionsPublisher.value.count },
            authorizationProvider: @escaping @MainActor () -> Bool = { LiveActivityService.authorizationInfo.areActivitiesEnabled },
            updateInterval: TimeInterval = 1,
        ) {
            self.activityControllerFactory = activityControllerFactory
            self.executingSessionCountProvider = executingSessionCountProvider
            self.authorizationProvider = authorizationProvider
            self.updateInterval = updateInterval
            currentActivity = existingActivityProvider()
        }

        func appWillEnterBackground() {
            autoDismissWhenCompleted = false
            // The activity is what the person sees from now on.
            sendWaiting()
        }

        func appDidEnterForeground() {
            autoDismissWhenCompleted = true
            if executingSessionCountProvider() <= 0 { endIfNeeded() }
        }

        /// A changed number of conversations is sent at once, the text count at most once per `updateInterval`: iOS limits
        /// how often an activity may be updated.
        func update(conversationCount: Int, streamingSessionTextCount: Int) {
            guard authorizationProvider(), !(autoDismissWhenCompleted && conversationCount <= 0) else { return endIfNeeded() }
            let state = FlowDownWidgetsAttributes.ContentState(conversationCount: conversationCount, streamingSessionTextCount: streamingSessionTextCount)
            if currentActivity != nil {
                waiting = state
                let wait = sent.map { $0.uptime + updateInterval - ProcessInfo.processInfo.systemUptime } ?? 0
                if wait <= 0 || sent?.state.conversationCount != conversationCount {
                    sendWaiting()
                } else if nextUpdate == nil {
                    nextUpdate = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(wait))
                        if !Task.isCancelled { self?.sendWaiting() }
                    }
                }
            } else {
                do {
                    currentActivity = try activityControllerFactory(FlowDownWidgetsAttributes(), state)
                    sent = (state, ProcessInfo.processInfo.systemUptime)
                } catch {
                    logger.error("unable to start live activity \(error.localizedDescription)")
                }
            }
        }

        private func sendWaiting() {
            nextUpdate?.cancel()
            nextUpdate = nil
            guard let activity = currentActivity, let state = waiting else { return }
            waiting = nil
            sent = (state, ProcessInfo.processInfo.systemUptime)
            let previous = sending
            sending = Task {
                await previous?.value
                await activity.update(state: state)
            }
        }

        func endIfNeeded() {
            guard let activity = currentActivity else { return }
            currentActivity = nil
            nextUpdate?.cancel()
            nextUpdate = nil
            waiting = nil
            sent = nil
            let previous = sending
            sending = nil
            Task {
                await previous?.value
                await activity.endImmediately()
            }
        }
    }
#endif
