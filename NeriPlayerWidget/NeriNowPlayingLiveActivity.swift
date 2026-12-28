import ActivityKit
import SwiftUI
import WidgetKit

/// Live Activity：鎖定畫面卡片 + Dynamic Island（compact / minimal / expanded）。
@available(iOS 16.1, *)
struct NeriNowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NeriNowPlayingAttributes.self) { context in
            // 鎖定畫面 / 通知橫幅
            HStack(spacing: 12) {
                Image(systemName: context.state.isPlaying ? "music.note" : "pause.circle.fill")
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(context.state.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !context.state.lyricLine.isEmpty {
                        Text(context.state.lyricLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text(context.state.isPlaying ? "播放中" : "已暫停")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .activityBackgroundTint(Color.black.opacity(0.75))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "neriplayer://now-playing"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.isPlaying ? "music.note" : "pause.circle.fill")
                        .font(.title3)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(context.state.title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(context.state.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if !context.state.lyricLine.isEmpty {
                        Text(context.state.lyricLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.isPlaying ? "music.note" : "pause.fill")
            } compactTrailing: {
                Text(context.state.title)
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: 80)
            } minimal: {
                Image(systemName: context.state.isPlaying ? "music.note" : "pause.fill")
            }
            .widgetURL(URL(string: "neriplayer://now-playing"))
        }
    }
}
