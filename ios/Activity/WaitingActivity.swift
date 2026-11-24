import ActivityKit
import SwiftUI
import WidgetKit

@main
struct CompanionWidgets: WidgetBundle {
    var body: some Widget {
        WaitingActivity()
    }
}

struct WaitingActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WaitingAttributes.self) { context in
            HStack(spacing: 12) {
                BrandMark()
                    .frame(width: 28, height: 28)
                WaitingLines(state: context.state)
                Spacer(minLength: 0)
            }
            .padding(16)
            .activityBackgroundTint(.black.opacity(0.6))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    BrandMark()
                        .frame(width: 28, height: 28)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    WaitingLines(state: context.state)
                }
            } compactLeading: {
                BrandMark()
                    .frame(width: 18, height: 18)
            } compactTrailing: {
                CountText(state: context.state)
            } minimal: {
                CountText(state: context.state)
            }
        }
    }
}

private struct WaitingLines: View {
    let state: WaitingAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(WaitingWords.headline(state))
                .font(.headline)
            if let detail = WaitingWords.detail(state) {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct CountText: View {
    let state: WaitingAttributes.ContentState

    var body: some View {
        Text(WaitingWords.leadingCount(state))
            .font(.system(.body, design: .rounded).weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(Brand.gradient)
    }
}

private struct BrandMark: View {
    var body: some View {
        Image(systemName: "visionpro")
            .resizable()
            .scaledToFit()
            .foregroundStyle(Brand.gradient)
    }
}
