#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
import SwiftUI
import WidgetKit

@main
struct ProjectionWidget: Widget {
    private func label(_ phase: ProjectionActivity.Phase) -> LocalizedStringKey {
        switch phase {
        case .battery: "Battery status"
        case .connecting: "Connecting"
        case .video: "CarPlay video active"
        case .reconnecting: "Reconnecting"
        }
    }

    @ViewBuilder
    private func batteryDetails(_ context: ActivityViewContext<ProjectionActivity>) -> some View {
        if context.state.showsBattery {
            if context.isStale || context.state.battery.isEmpty {
                Text("Waiting for battery data").font(.caption)
            } else {
                Text(context.state.battery.joined(separator: " · ")).font(.caption)
            }
        }
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ProjectionActivity.self) { context in
            HStack {
                Image(systemName: context.state.phase.symbol)
                VStack(alignment: .leading) {
                    Text(label(context.state.phase)).font(.headline)
                    if context.state.phase != .battery { Text(context.attributes.output).lineLimit(1) }
                    batteryDetails(context)
                }
                Spacer()
                if context.state.phase != .battery {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit().multilineTextAlignment(.trailing)
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(label(context.state.phase), systemImage: context.state.phase.symbol)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.phase != .battery { Text(context.attributes.output).lineLimit(1) }
                    batteryDetails(context)
                }
            } compactLeading: {
                Image(systemName: context.state.phase.symbol)
            } compactTrailing: {
                if !context.isStale, let battery = context.state.battery.first {
                    Text(battery).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                } else if context.state.showsBattery {
                    Text("Waiting").lineLimit(1).minimumScaleFactor(0.75)
                } else {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit().frame(width: 48)
                }
            } minimal: {
                Image(systemName: context.state.phase.symbol)
            }
        }
    }
}
#else
// iOS 15 / macOS：没有 ActivityKit，提供一个静态占位 Widget，
// 保证扩展仍有 @main 入口，避免低版本系统上因符号缺失而崩溃。
import SwiftUI
import WidgetKit

@main
struct ProjectionWidgetPlaceholder: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ProjectionWidgetPlaceholder", provider: PlaceholderProvider()) { _ in
            EmptyView()
        }
        .configurationDisplayName("CarWithin")
        .description("CarPlay projection status")
    }
}

struct PlaceholderProvider: TimelineProvider {
    func placeholder(in context: Context) -> Date { Date() }
    func getSnapshot(in context: Context, completion: @escaping (Date) -> Void) { completion(Date()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Date>) -> Void) {
        completion(Timeline(entries: [Date()], policy: .never))
    }
}
#endif
