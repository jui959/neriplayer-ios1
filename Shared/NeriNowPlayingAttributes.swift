import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

/// 主 App 與 Widget extension 共用的常數與模型。
/// 本檔案同時被兩個 target include（見 project.yml 的 Shared sources）。
enum NeriAppGroup {
    static let identifier = "group.com.neri.player"
    static let snapshotKey = "now_playing_snapshot"

    static var defaults: UserDefaults? {
        UserDefaults(suiteName: identifier)
    }
}

/// 寫入 App Group、供 WidgetKit 小組件讀取的當前播放快照。
struct NowPlayingSnapshot: Codable, Equatable {
    var title: String
    var artist: String
    var coverURL: String
    var isPlaying: Bool
    var lyricLine: String
    var updatedAt: Date

    static let placeholder = NowPlayingSnapshot(
        title: "音理",
        artist: "尚未播放",
        coverURL: "",
        isPlaying: false,
        lyricLine: "",
        updatedAt: Date(timeIntervalSince1970: 0)
    )

    static func load() -> NowPlayingSnapshot {
        guard let data = NeriAppGroup.defaults?.data(forKey: NeriAppGroup.snapshotKey),
              let snapshot = try? JSONDecoder().decode(NowPlayingSnapshot.self, from: data)
        else { return .placeholder }
        return snapshot
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        NeriAppGroup.defaults?.set(data, forKey: NeriAppGroup.snapshotKey)
    }
}

#if canImport(ActivityKit)
/// Live Activity（鎖定畫面 / Dynamic Island）屬性。
/// 靜態屬性放曲目識別，動態狀態放會變的顯示內容。
@available(iOS 16.1, *)
struct NeriNowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        var lyricLine: String
    }

    /// 曲目穩定識別（channelId:audioId），換歌時用來判斷是否重建 Activity。
    var trackKey: String
}
#endif
