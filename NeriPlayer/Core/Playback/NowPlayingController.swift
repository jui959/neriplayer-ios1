import Foundation
import MediaPlayer
import UIKit

/// 鎖定畫面 / 控制中心「正在播放」資訊與遠端控制。
///
/// 之前專案完全沒有連結 MediaPlayer：背景能播（Info.plist 已宣告
/// UIBackgroundModes audio、AudioEngine 已設 AVAudioSession .playback），
/// 但鎖定畫面不顯示專輯封面 / 歌名、耳機與控制中心也無法控制。
/// 本類別補上 MPNowPlayingInfoCenter + MPRemoteCommandCenter，
/// 遠端操作一律回呼 AppCoordinator 的既有邏輯（togglePlay / skip / seek），
/// 因此一起聽的同步訊息（sendPlay / sendPause / sendSeek / sendSetTrack）
/// 會照常送出，不會被遠端控制繞過。
@MainActor
final class NowPlayingController {

    /// 遠端控制回呼（由 AppCoordinator 設定）
    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onSeek: ((Int64) -> Void)?

    private var currentTrackKey: String?
    private var artworkImage: UIImage?
    private var artworkURLString: String?
    private var artworkTask: Task<Void, Never>?
    /// 最近一次 update 的引數，封面下載完成後用同一組引數重刷 info
    private var lastUpdate: (track: Track, isPlaying: Bool, positionMs: Int64,
                             durationMs: Int64, canSkip: Bool)?

    init() {
        setupRemoteCommands()
    }

    // MARK: - Remote commands

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPlay?() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPause?() }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onTogglePlayPause?() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onNext?() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPrevious?() }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let ms = Int64(max(0, positionEvent.positionTime) * 1000)
            Task { @MainActor in self?.onSeek?(ms) }
            return .success
        }
        // 不支援的控制明確停用，避免控制中心顯示按了沒反應的按鈕
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.changePlaybackRateCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
    }

    // MARK: - Now playing info

    /// 更新鎖定畫面資訊。切歌、播放、暫停、seek、時長確定時呼叫；
    /// 已播時間 + 播放速率會由系統自行推進，不需要每秒重刷。
    func update(track: Track, isPlaying: Bool, positionMs: Int64,
                durationMs: Int64, canSkip: Bool) {
        lastUpdate = (track, isPlaying, positionMs, durationMs, canSkip)

        let key = track.stableKey
        if key != currentTrackKey {
            currentTrackKey = key
            artworkImage = nil
            artworkURLString = nil
            artworkTask?.cancel()
            artworkTask = nil
        }
        loadArtworkIfNeeded(for: track)

        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = canSkip
        center.previousTrackCommand.isEnabled = canSkip

        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = track.name
        info[MPMediaItemPropertyArtist] = track.artist
        if let album = track.album, !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        let durationSec = Double(max(0, durationMs)) / 1000.0
        if durationSec > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSec
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
            Double(max(0, positionMs)) / 1000.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let artworkImage {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: artworkImage.size) { _ in artworkImage }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    /// 停止播放 / 無曲目時清除鎖定畫面資訊。
    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        currentTrackKey = nil
        artworkImage = nil
        artworkURLString = nil
        lastUpdate = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    // MARK: - Artwork

    private func loadArtworkIfNeeded(for track: Track) {
        guard let cover = track.coverUrl, !cover.isEmpty else { return }
        // 網易雲 / B 站封面常見 http:// 或 // 開頭，統一補成 https
        var normalized = cover
        if normalized.hasPrefix("//") {
            normalized = "https:" + normalized
        } else if normalized.hasPrefix("http://") {
            normalized = "https://" + normalized.dropFirst("http://".count)
        }
        guard normalized != artworkURLString else { return }
        guard let url = URL(string: normalized) else { return }
        artworkURLString = normalized
        artworkTask?.cancel()
        let expectedKey = track.stableKey
        artworkTask = Task { [weak self] in
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            if let host = url.host?.lowercased(),
               host.hasSuffix("hdslb.com") || host.hasSuffix("bilibili.com") {
                request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            }
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let image = UIImage(data: data) else { return }
            guard let self, !Task.isCancelled, self.currentTrackKey == expectedKey else { return }
            self.artworkImage = image
            // 用最近一次的播放引數重刷，把封面補進鎖定畫面
            if let last = self.lastUpdate, last.track.stableKey == expectedKey {
                self.update(track: last.track, isPlaying: last.isPlaying,
                            positionMs: last.positionMs, durationMs: last.durationMs,
                            canSkip: last.canSkip)
            }
        }
    }
}
