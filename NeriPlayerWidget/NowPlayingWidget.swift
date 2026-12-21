import SwiftUI
import WidgetKit

/// 主畫面小元件：顯示 App Group 快照中的當前歌曲，點按開啟 App。
/// 播放控制需 iOS 17 AppIntent，iOS 16 先做唯讀顯示 + 深連結。
struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let snapshot: NowPlayingSnapshot
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (NowPlayingEntry) -> Void) {
        completion(NowPlayingEntry(date: Date(), snapshot: NowPlayingSnapshot.load()))
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        // 主 App 在曲目/播放狀態變化時呼叫 reloadAllTimelines 主動重新整理；
        // 這裡的週期重新整理只是保底。
        let entry = NowPlayingEntry(date: Date(), snapshot: NowPlayingSnapshot.load())
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date()
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct NowPlayingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: NowPlayingEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: entry.snapshot.isPlaying ? "music.note" : "pause.circle")
                Text("音理")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(entry.snapshot.title)
                .font(family == .systemSmall ? .headline : .title3.weight(.semibold))
                .lineLimit(2)
            Text(entry.snapshot.artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if family != .systemSmall, !entry.snapshot.lyricLine.isEmpty {
                Text(entry.snapshot.lyricLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Text(entry.snapshot.isPlaying ? "播放中" : "已暫停")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        .widgetURL(URL(string: "neriplayer://now-playing"))
    }
}

struct NowPlayingWidget: Widget {
    let kind = "com.neri.player.nowplaying"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: NowPlayingProvider()) { entry in
            if #available(iOS 17.0, *) {
                NowPlayingWidgetView(entry: entry)
                    .containerBackground(.fill.tertiary, for: .widget)
            } else {
                NowPlayingWidgetView(entry: entry)
            }
        }
        .configurationDisplayName("現在播放")
        .description("顯示音理目前播放的歌曲")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
