import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RecordingWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingAttributes.self) { context in
            HStack {
                Image(systemName: context.state.running ? "mic.fill" : "mic.slash.fill").foregroundStyle(.red)
                Text(context.state.running ? "Recording" : "Interrupted - open the app")
                Spacer()
                Text(context.attributes.started, style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.running ? "Recording" : "Interrupted - open the app")
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.attributes.started, style: .timer).monospacedDigit().multilineTextAlignment(.center)
                }
            } compactLeading: {
                Image(systemName: context.state.running ? "mic.fill" : "mic.slash.fill").foregroundStyle(.red)
            } compactTrailing: {
                Text(context.attributes.started, style: .timer).monospacedDigit().frame(maxWidth: 56)
            } minimal: {
                Image(systemName: context.state.running ? "mic.fill" : "mic.slash.fill").foregroundStyle(.red)
            }
        }
    }
}
