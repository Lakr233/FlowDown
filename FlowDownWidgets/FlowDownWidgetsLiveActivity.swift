import ActivityKit
import SwiftUI
import WidgetKit

@main
struct FlowDownWidgetsBundle: WidgetBundle {
    var body: some Widget { FlowDownWidgetsLiveActivity() }
}

struct FlowDownWidgetsLiveActivity: Widget {
    private static let liveActivityURL = URL(string: "flowdown://live-activity")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FlowDownWidgetsAttributes.self) { context in
            HStack(spacing: 16) {
                Image(systemName: "bird").font(.largeTitle).bold()
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 4) {
                        Text(String("FlowDown")).bold()
                        Spacer()
                        Group {
                            if context.state.isFinished {
                                Image(systemName: "checkmark.circle.fill")
                            } else {
                                Image(systemName: "arrow.down")
                                Text(String(context.state.streamingSessionTextCount))
                            }
                        }
                        .monospaced().opacity(0.5)
                    }
                    Text(context.state.statusText).contentTransition(.numericText())
                }
                .font(.body)
            }
            .foregroundStyle(.white).padding()
            .animation(.interactiveSpring, value: context.state)
            .activityBackgroundTint(.accent).activitySystemActionForegroundColor(.white)
            .widgetURL(Self.liveActivityURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "bird.fill").bold()
                        Text(context.state.statusText).contentTransition(.numericText()).animation(.interactiveSpring, value: context.state)
                    }
                    .font(.footnote)
                }
            } compactLeading: {
                birdBadge(for: context.state)
            } compactTrailing: {
                Group {
                    if context.state.isFinished {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.accent)
                    } else {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.down")
                            Text(String(context.state.streamingSessionTextCount)).contentTransition(.numericText())
                        }
                        .font(.footnote)
                    }
                }
                .animation(.interactiveSpring, value: context.state)
            } minimal: {
                birdBadge(for: context.state).widgetURL(Self.liveActivityURL)
            }
        }
    }

    private func birdBadge(for state: FlowDownWidgetsAttributes.ContentState) -> some View {
        Image(systemName: "bird.fill").foregroundStyle(state.isFinished ? .accent : .white).animation(.interactiveSpring, value: state)
    }
}

private extension FlowDownWidgetsAttributes.ContentState {
    var isFinished: Bool { conversationCount <= 0 }
    var statusText: String {
        isFinished ? String(localized: "All conversation(s) completed.") : String(localized: "Streaming \(conversationCount) conversation(s).")
    }
}

#Preview("Notification", as: .content, using: FlowDownWidgetsAttributes()) { FlowDownWidgetsLiveActivity() } contentStates: {
    FlowDownWidgetsAttributes.ContentState(conversationCount: 0, streamingSessionTextCount: 0)
    FlowDownWidgetsAttributes.ContentState(conversationCount: 1, streamingSessionTextCount: 100)
    FlowDownWidgetsAttributes.ContentState(conversationCount: 0, streamingSessionTextCount: 114_514)
}
