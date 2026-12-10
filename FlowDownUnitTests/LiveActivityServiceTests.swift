@testable import FlowDown
import Foundation
import Testing

#if canImport(ActivityKit) && os(iOS) && !targetEnvironment(macCatalyst)
    @Suite(.serialized)
    struct LiveActivityServiceTests {
        @Test
        @MainActor
        func `update creates a live activity and forwards later updates through the injected controller`() async {
            let controller = LiveActivityControllerSpy()
            let service = makeService(existing: nil, executing: 1, authorized: true) { _, state in
                controller.recordRequest(state)
                return controller
            }

            service.update(conversationCount: 2, streamingSessionTextCount: 8)
            service.update(conversationCount: 3, streamingSessionTextCount: 13)
            let reached = await FlowDownTestContext.waitUntil(timeout: .seconds(1)) { controller.requested.count == 1 && controller.updated.count == 1 }
            #expect(reached && controller.requested.first?.conversationCount == 2)
            #expect(controller.updated.last?.conversationCount == 3 && controller.updated.last?.streamingSessionTextCount == 13)
        }

        @Test
        @MainActor
        func `foreground without running sessions and disabled authorization both end existing activity`() async {
            let fgController = LiveActivityControllerSpy()
            let fgService = makeService(existing: fgController, executing: 0, authorized: true)
            fgService.appWillEnterBackground()
            fgService.appDidEnterForeground()
            let fgEnded = await FlowDownTestContext.waitUntil(timeout: .seconds(1)) { fgController.ended == 1 }
            #expect(fgEnded && fgController.ended == 1)

            let offController = LiveActivityControllerSpy()
            let offService = makeService(existing: offController, executing: 1, authorized: false)
            offService.update(conversationCount: 1, streamingSessionTextCount: 5)
            let offEnded = await FlowDownTestContext.waitUntil(timeout: .seconds(1)) { offController.ended == 1 }
            #expect(offEnded && offController.ended == 1 && offController.updated.isEmpty)
        }

        @MainActor
        private func makeService(
            existing: (any LiveActivityControlling)?, executing: Int, authorized: Bool,
            factory: ((FlowDownWidgetsAttributes, FlowDownWidgetsAttributes.ContentState) -> any LiveActivityControlling)? = nil,
        ) -> LiveActivityService {
            LiveActivityService(
                existingActivityProvider: { existing },
                activityControllerFactory: { attributes, state in
                    if let factory { return factory(attributes, state) }
                    Issue.record("No new live activity should be requested in this scenario")
                    return existing ?? LiveActivityControllerSpy()
                },
                executingSessionCountProvider: { executing },
                authorizationProvider: { authorized },
            )
        }
    }

    private final class LiveActivityControllerSpy: LiveActivityControlling {
        private(set) var requested: [FlowDownWidgetsAttributes.ContentState] = []
        private(set) var updated: [FlowDownWidgetsAttributes.ContentState] = []
        private(set) var ended = 0

        func recordRequest(_ state: FlowDownWidgetsAttributes.ContentState) { requested.append(state) }
        func update(state: FlowDownWidgetsAttributes.ContentState) async { updated.append(state) }
        func endImmediately() async { ended += 1 }
    }
#endif
