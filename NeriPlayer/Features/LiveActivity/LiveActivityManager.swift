import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Live Activity 啟停與更新。iOS 16.1 以下或使用者未授權時全部 no-op。
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private init() {}

    #if canImport(ActivityKit)
    private var activity: Any? // Activity<NeriNowPlayingAttributes>，以 Any 避開 availability 儲存限制
    private var currentTrackKey: String?
    #endif

    /// 播放中呼叫：同曲更新狀態、換曲重建、暫停只更新圖示狀態。
    func sync(trackKey: String, title: String, artist: String,
              isPlaying: Bool, lyricLine: String) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let state = NeriNowPlayingAttributes.ContentState(
            title: title, artist: artist, isPlaying: isPlaying, lyricLine: lyricLine)

        if let existing = activity as? Activity<NeriNowPlayingAttributes>,
           currentTrackKey == trackKey {
            Task { await existing.update(using: state) }
            return
        }

        // 換曲：先結束舊的再開新的，避免鎖定畫面疊兩張卡。
        endCurrent()
        do {
            let attributes = NeriNowPlayingAttributes(trackKey: trackKey)
            activity = try Activity.request(attributes: attributes,
                                            contentState: state,
                                            pushType: nil)
            currentTrackKey = trackKey
        } catch {
            activity = nil
            currentTrackKey = nil
        }
        #endif
    }

    /// 無當前曲目（佇列清空）時結束。
    func endCurrent() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else { return }
        if let existing = activity as? Activity<NeriNowPlayingAttributes> {
            Task { await existing.end(dismissalPolicy: .immediate) }
        }
        activity = nil
        currentTrackKey = nil
        #endif
    }
}
