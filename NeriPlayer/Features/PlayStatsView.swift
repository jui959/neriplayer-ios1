import SwiftUI

// MARK: - 聽歌報告（播放統計）

/// 本地播放統計：今日 / 本週 / 總計次數與聆聽時長、最常聽歌手與歌曲排行、
/// 最近播放。資料只存本機（PlayStatsManager），入口在音樂庫。
struct PlayStatsView: View {
    @ObservedObject private var stats = PlayStatsManager.shared
    @State private var showClearConfirm = false

    var body: some View {
        List {
            if stats.records.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text("還沒有播放紀錄")
                            .font(.headline)
                        Text("播放歌曲後，這裡會統計今日、本週與總計的播放次數、聆聽時長，以及最常聽的歌手與歌曲。紀錄只儲存在這臺裝置。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
            } else {
                Section("總覽") {
                    summaryRow(title: "今日", summary: stats.todaySummary)
                    summaryRow(title: "本週", summary: stats.thisWeekSummary)
                    summaryRow(title: "總計", summary: stats.totalSummary)
                }

                let artists = stats.topArtists(limit: 10)
                if !artists.isEmpty {
                    Section("最常聽歌手") {
                        ForEach(Array(artists.enumerated()), id: \.element.id) { idx, item in
                            rankRow(index: idx, item: item,
                                    maxCount: artists.first?.playCount ?? 1)
                        }
                    }
                }

                let tracks = stats.topTracks(limit: 10)
                if !tracks.isEmpty {
                    Section("最常聽歌曲") {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, item in
                            rankRow(index: idx, item: item,
                                    maxCount: tracks.first?.playCount ?? 1)
                        }
                    }
                }

                Section("最近播放") {
                    ForEach(stats.recentRecords(limit: 30)) { record in
                        HStack(spacing: 10) {
                            AsyncImage(url: URL(string: record.coverUrl ?? "")) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                ZStack {
                                    Color.gray.opacity(0.22)
                                    Image(systemName: "music.note")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.name).lineLimit(1)
                                Text(record.artist)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(Self.timeText(record.playedAtMs))
                                    .font(.caption2).foregroundStyle(.secondary)
                                Text("聽了 \(PlayStatsManager.formatListened(record.listenedMs))")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清除播放統計", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("聽歌報告")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清除全部播放統計？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                stats.clearHistory()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只刪除本機統計紀錄，不影響收藏、歌單與下載。")
        }
    }

    private func summaryRow(title: String, summary: PlayStatsSummary) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(summary.playCount) 次")
                .foregroundStyle(.secondary)
            Text(PlayStatsManager.formatListened(summary.listenedMs))
                .fontWeight(.semibold)
                .frame(minWidth: 92, alignment: .trailing)
        }
    }

    private func rankRow(index: Int, item: PlayStatsRankItem, maxCount: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.headline)
                .foregroundStyle(index < 3 ? Color.orange : Color.secondary)
                .frame(width: 24)
            if let cover = item.coverUrl, !cover.isEmpty {
                AsyncImage(url: URL(string: cover)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    ZStack {
                        Color.gray.opacity(0.22)
                        Image(systemName: "music.note")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).lineLimit(1)
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                // 次數比例條
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.gray.opacity(0.18))
                        Capsule().fill(Color.accentColor)
                            .frame(width: geo.size.width
                                   * CGFloat(item.playCount) / CGFloat(max(1, maxCount)))
                    }
                }
                .frame(height: 4)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(item.playCount) 次")
                    .font(.caption).fontWeight(.semibold)
                Text(PlayStatsManager.formatListened(item.listenedMs))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private static func timeText(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let calendar = Calendar.current
        let formatter = DateFormatter()
        if calendar.isDateInToday(date) {
            formatter.dateFormat = "今天 HH:mm"
        } else if calendar.isDateInYesterday(date) {
            formatter.dateFormat = "昨天 HH:mm"
        } else {
            formatter.dateFormat = "M/d HH:mm"
        }
        return formatter.string(from: date)
    }
}
