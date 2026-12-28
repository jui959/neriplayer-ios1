import Foundation
import Combine
import UIKit
import AVFoundation
import MediaPlayer

/// Central coordinator binding playback, listen-together sync and lyrics.
@MainActor
final class AppCoordinator: ObservableObject {

    @Published var queue: [Track] = []
    @Published var currentIndex: Int = 0
    @Published var isPlaying = false
    @Published var positionMs: Int64 = 0
    @Published var repeatMode: Int = 0
    @Published var shuffleEnabled = false
    @Published var lyrics: [LyricLine] = []
    /// 歌詞載入中（歌詞頁顯示「載入歌詞中…」而非誤判為無歌詞）
    @Published var lyricsLoading = false
    @Published var activeLyricIndex: Int?
    @Published var statusMessage: String = ""
    @Published var activeSource: String = SourceRegistry.neteaseId {
        didSet { UserDefaults.standard.set(activeSource, forKey: "active_source") }
    }
    /// 首頁「繼續播放」：最近播放過的網易雲佇列（本地持久化，最多 6 條）
    @Published var recentPlays: [RecentPlay] = []
    /// 「我喜歡的歌單」（本地收藏，UserDefaults 持久化；愛心按鈕加入/移除）
    @Published var likedTracks: [Track] = []
    /// 「重新同步本地最愛到 Spotify」進行中（設定頁按鈕顯示進度、防重複點）
    @Published private(set) var isResyncingLikedToSpotify = false
    /// 收藏歌單（本地持久化；網易雲/Spotify 同步到帳號）
    @Published var favoritePlaylists: [FavoritePlaylist] = []
    /// 本地自建歌單（UserDefaults JSON 持久化；媒體庫「我的歌單」）
    @Published var localPlaylists: [LocalPlaylist] = []
    /// 播放倍速（本機 AVPlayer rate；一起聽房間內固定 1.0，見 setPlaybackRate）
    @Published private(set) var playbackRate: Double = 1.0
    /// 睡眠定時選定的分鐘數（nil = 未設定分鐘定時）
    @Published private(set) var sleepTimerMinutes: Int?
    /// 睡眠定時剩餘秒數（播放頁顯示；nil = 無分鐘定時）
    @Published private(set) var sleepTimerRemainingSeconds: Int?
    /// 播完本首後停止（睡眠定時）
    @Published private(set) var sleepAfterCurrentTrack = false
    /// 睡眠定時淡出音量中（播放頁可取消）
    @Published private(set) var sleepTimerFading = false
    /// 睡眠定時已在本機暫停、且在房間內抑制遠端喚醒中
    @Published private(set) var sleepLocalPauseActive = false
    /// 換源播放的原曲對映：顯示曲目 key（channelId:audioId）→ 原曲（Spotify）。
    /// 愛心狀態/收藏/同步一律以原曲為準，不因換源變成另一首。
    private var likedOriginByKey: [String: Track] = [:]
    /// Spotify 換源佇列的待匹配佔位：spotify track id → 原始項目。
    /// 佇列先放佔位曲目保順序，輪到哪首才匹配哪首（點的那首先播，
    /// 不等整個歌單匹配完）；匹配成功就把佔位換成實際音源曲目。
    private var spotifyPendingById: [String: SpotifyTrackItem] = [:]
    /// Spotify 換源成功匹配快取（嚴格原曲門檻版，持久化）：
    /// spotify track id → 實際音源曲目。重播同一首不重搜。
    private var spotifyAltMatchCache: [String: Track] = [:]
    private var spotifyPrefetchTask: Task<Void, Never>?
    /// 愛心跨來源同步：按愛心時除了原來源帳號，也自動匹配同一首歌
    /// 同步到另一個已連結帳號（網易雲 ↔ Spotify）。預設開啟，
    /// 設定頁可關閉回到只同步原來源。
    @Published var crossSourceLikeSyncEnabled: Bool = true {
        didSet { UserDefaults.standard.set(crossSourceLikeSyncEnabled, forKey: "like_cross_source_sync") }
    }
    /// 跨來源匹配快取："<channelId>:<audioId>-><targetChannelId>" → 對應來源
    /// track id（UserDefaults JSON 持久化），避免每次按愛心都重搜。
    /// 只快取成功匹配；找不到不快取，之後曲庫上架了還能再試。
    private var likeMatchCache: [String: String] = [:]
    /// 愛心同步世代計數：快速連點時只讓最後一次同步更新提示文字，
    /// 避免舊的非同步結果蓋掉新狀態。
    private var likeSyncGeneration = 0
    /// 網易雲無完整音源時自動切換 B 站音源（對齊原版 neteaseAutoSourceSwitchEnabled）
    @Published var autoBiliSourceEnabled: Bool = true {
        didSet { UserDefaults.standard.set(autoBiliSourceEnabled, forKey: "netease_auto_bili_source") }
    }
    /// 網易雲無法播放時優先匹配本地曲庫（對齊原版 neteaseLocalSourceFallbackEnabled）
    @Published var autoLocalSourceEnabled: Bool = true {
        didSet { UserDefaults.standard.set(autoLocalSourceEnabled, forKey: "netease_auto_local_source") }
    }
    /// 當前實際播放音訊來源標記（自動換源 / 試聽片段時非空，用於播放欄徽標與提示）
    @Published var activeAudioSourceLabel: String?
    /// 試聽片段等提示文案
    @Published var activeAudioNotice: String?
    /// 當前實際播放音質（介面/音軌實際回傳，播放頁與迷你播放列顯示，
    /// 讓使用者確認沒被壓縮降級；本機偏好，不同步一起聽房間）。
    @Published var activeQualityLabel: String?
    /// 音質被降級時的原因（無會員/地區限制/未登入等），未降級為 nil。
    @Published var activeQualityDowngradeReason: String?
    /// 本曲已匹配到的 B 站自動換源候選（key = "channelId:audioId"）
    private var activeAutoBiliCandidate: [String: (bvid: String, cid: String, title: String)] = [:]
    /// B 站自動換源候選快取（key = "channelId:audioId"）
    private var autoBiliCache: [String: (bvid: String, cid: String, title: String)] = [:]
    /// B 站自動換源已解析音訊快取（key = "channelId:audioId:bvid"，15 分鐘有效）
    private var autoBiliAudioCache: [String: (audio: ResolvedAudio, at: Date)] = [:]
    /// B 站搜尋原始結果短快取（key = "query|durationFilter"，60 秒有效，用於失敗重試/備用候選重解析提速）
    private var biliSearchCache: [String: (items: [BiliVideo], at: Date)] = [:]
    /// 已解析但未使用的備用音訊流（原版 PlaybackUrlCandidate：主候選失敗時直接嘗試）
    private var backupStreams: [String: [ResolvedAudio]] = [:]
    /// 連續播放失敗計數（原版 consecutivePlayFailures，上限 MAX_CONSECUTIVE_FAILURES = 10）
    private var consecutivePlayFailures = 0
    /// 當前曲目已進行過的執行中失敗重新整理次數（原版 URL 重新整理冷卻：每首歌只重新整理一次後轉入失敗推進）
    private var refreshAttempts = 0
    // 睡眠定時（純本機行為，不送一起聽同步）
    private var sleepTimerTask: Task<Void, Never>?
    private var sleepTimerEndDate: Date?
    private var sleepFadeGeneration = 0
    private var sleepFadeSavedVolume: Float?
    /// 睡眠本機暫停當下的位置與時間（房主心跳虛擬進度 / 手動續播對齊用）
    private var sleepPausedPositionMs: Int64 = 0
    private var sleepPausedAt: Date?
    /// 睡眠抑制期間最近一次遠端狀態（聽眾手動續播時對齊房間進度）
    private var sleepSuppressedRemotePositionMs: Int64?
    private var sleepSuppressedRemoteAt: Date?
    private var sleepSuppressedRemotePlaying = false

    let engine = AudioEngine()
    /// 鎖定畫面 / 控制中心專輯顯示與遠端控制
    let nowPlaying = NowPlayingController()
    let ltw = LTWClient()
    let netease = NeteaseAPI.shared
    let bilibili = BilibiliAPI.shared
    let youtube = YouTubeMusicAPI.shared
    let spotify = SpotifyAPI.shared
    let local = LocalLibrary()

    var currentSourceName: String { SourceRegistry.displayName(activeSource) }

    /// Whether this device is the room controller (房主).
    @Published private(set) var isController = false
    private var cancellables = Set<AnyCancellable>()
    private var startTask: Task<Void, Never>?
    /// 播放意圖世代：每次新的切歌/播放意圖 +1。非同步換源/解析完成時
    /// 世代已變代表使用者已切到別首，舊結果一律丟棄，絕不把舊歌的
    /// 音訊裝到新歌的顯示上（一起聽成員對、自己錯的主因之一）。
    private var playGeneration = 0

    /// 開始一次新的播放意圖，回傳世代編號供非同步路徑核對。
    @discardableResult
    private func beginPlayIntent() -> Int {
        playGeneration += 1
        startTask?.cancel()
        return playGeneration
    }

    private func isCurrentGeneration(_ generation: Int?) -> Bool {
        generation == nil || generation == playGeneration
    }

    var currentTrack: Track? {
        guard currentIndex >= 0, currentIndex < queue.count else { return nil }
        return queue[currentIndex]
    }

    var roomInviteLink: String? {
        // 沒有 joinSecret 的連結別人加不進來，不要顯示假邀請連結
        guard let rid = ltw.roomId, ltw.isController,
              let secret = ltw.joinSecret, !secret.isEmpty else { return nil }
        return ltw.makeInviteLink(roomId: rid, joinSecret: secret)
    }

    init() {
        if let saved = UserDefaults.standard.string(forKey: "active_source") {
            activeSource = saved
        }
        if let data = UserDefaults.standard.data(forKey: "recent_plays"),
           let items = try? JSONDecoder().decode([RecentPlay].self, from: data) {
            recentPlays = items
        }
        if let data = UserDefaults.standard.data(forKey: "liked_tracks"),
           let items = try? JSONDecoder().decode([Track].self, from: data) {
            likedTracks = items
        }
        if let data = UserDefaults.standard.data(forKey: "favorite_playlists"),
           let items = try? JSONDecoder().decode([FavoritePlaylist].self, from: data) {
            favoritePlaylists = items
        }
        if let data = UserDefaults.standard.data(forKey: "local_playlists"),
           let items = try? JSONDecoder().decode([LocalPlaylist].self, from: data) {
            localPlaylists = items
        }
        if let savedRate = UserDefaults.standard.object(forKey: "playback_rate") as? Double,
           Self.playbackRateOptions.contains(savedRate) {
            playbackRate = savedRate
        }
        // 2026-12-27 換源改原曲硬門檻：舊版寬鬆匹配存下的原曲對映與
        // 愛心匹配快取可能指向鋼琴版/錯歌，整批作廢換新 key，不再重用。
        UserDefaults.standard.removeObject(forKey: "liked_origin_map")
        UserDefaults.standard.removeObject(forKey: "like_match_cache")
        if let data = UserDefaults.standard.data(forKey: "liked_origin_map_v2_exact"),
           let map = try? JSONDecoder().decode([String: Track].self, from: data) {
            likedOriginByKey = map
        }
        if UserDefaults.standard.object(forKey: "netease_auto_bili_source") != nil {
            autoBiliSourceEnabled = UserDefaults.standard.bool(forKey: "netease_auto_bili_source")
        } else if UserDefaults.standard.object(forKey: "auto_fallback_source") != nil {
            // 相容 0.3.1 舊開關
            autoBiliSourceEnabled = UserDefaults.standard.bool(forKey: "auto_fallback_source")
        }
        if UserDefaults.standard.object(forKey: "netease_auto_local_source") != nil {
            autoLocalSourceEnabled = UserDefaults.standard.bool(forKey: "netease_auto_local_source")
        }
        if UserDefaults.standard.object(forKey: "like_cross_source_sync") != nil {
            crossSourceLikeSyncEnabled = UserDefaults.standard.bool(forKey: "like_cross_source_sync")
        }
        if let data = UserDefaults.standard.data(forKey: "like_match_cache_v2_exact"),
           let cache = try? JSONDecoder().decode([String: String].self, from: data) {
            likeMatchCache = cache
        }
        if let data = UserDefaults.standard.data(forKey: "spotify_alt_match_cache_v2_exact"),
           let cache = try? JSONDecoder().decode([String: Track].self, from: data) {
            spotifyAltMatchCache = cache
        }
        // 把子物件的變更轉發給 AppCoordinator，保證觀察 app 的檢視能隨一起聽/帳號狀態重新整理
        ltw.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &cancellables)
        netease.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &cancellables)
        bilibili.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &cancellables)
        youtube.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &cancellables)
        spotify.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &cancellables)
        ltw.onEvent = { [weak self] event in
            Task { @MainActor in self?.handleLTWEvent(event) }
        }
        ltw.playbackProvider = { [weak self] in
            guard let self else {
                return LTWLocalPlayback(track: nil, queue: [], currentIndex: 0, positionMs: 0,
                                        isPlaying: false, repeatMode: 0, shuffleEnabled: false)
            }
            if self.sleepLocalPauseActive, self.ltw.isInRoom {
                // 睡眠定時只停本機：房主心跳仍回報房間原本的播放狀態與
                // 虛擬推進的位置，避免心跳把本機暫停同步給所有成員。
                return LTWLocalPlayback(track: self.currentTrack, queue: self.queue,
                                        currentIndex: self.currentIndex,
                                        positionMs: self.sleepVirtualPositionMs(),
                                        isPlaying: self.sleepSuppressedRemotePlaying,
                                        repeatMode: self.repeatMode,
                                        shuffleEnabled: self.shuffleEnabled)
            }
            return LTWLocalPlayback(track: self.currentTrack, queue: self.queue,
                                    currentIndex: self.currentIndex, positionMs: self.positionMs,
                                    isPlaying: self.isPlaying, repeatMode: self.repeatMode,
                                    shuffleEnabled: self.shuffleEnabled)
        }

        engine.$currentTime
            .receive(on: DispatchQueue.main)
            .sink { [weak self] seconds in
                guard let self else { return }
                let newPositionMs = Int64(max(0, seconds) * 1000)
                // 4Hz tick 只在值真的變了才寫 @Published，避免播放頁/歌詞
                // 整表跟著重繪造成卡頓（台語歌逐字歌詞尤其明顯）。
                if newPositionMs != self.positionMs {
                    self.positionMs = newPositionMs
                }
                // 聽歌報告：本地播放統計心跳（個人行為，不進一起聽同步）
                PlayStatsManager.shared.heartbeat(
                    track: self.engine.currentTrack,
                    positionSeconds: seconds,
                    isPlaying: self.engine.isPlaying,
                    durationSeconds: self.engine.duration)
                let newLyricIndex = LyricParser.activeIndex(for: self.positionMs, in: self.lyrics)
                if newLyricIndex != self.activeLyricIndex {
                    self.activeLyricIndex = newLyricIndex
                }
                self.reconcilePlaybackRateAndNowPlaying()
            }
            .store(in: &cancellables)

        engine.onTrackEnded = { [weak self] in
            Task { @MainActor in self?.handleTrackEnded() }
        }
        engine.onPlaybackFailed = { [weak self] reason in
            Task { @MainActor in self?.handlePlaybackFailed(reason) }
        }

        // 鎖定畫面 / 控制中心 / 耳機遠端控制：全部走既有邏輯，
        // 一起聽同步訊息照常送出，不繞過房主/聽眾規則。
        nowPlaying.onPlay = { [weak self] in
            guard let self, !self.isPlaying else { return }
            self.togglePlay()
        }
        nowPlaying.onPause = { [weak self] in
            guard let self, self.isPlaying else { return }
            self.togglePlay()
        }
        nowPlaying.onTogglePlayPause = { [weak self] in self?.togglePlay() }
        nowPlaying.onNext = { [weak self] in self?.skipNext() }
        nowPlaying.onPrevious = { [weak self] in self?.skipPrevious() }
        nowPlaying.onSeek = { [weak self] ms in self?.seek(to: ms) }

        // 實際時長確定後（readyToPlay）補刷鎖定畫面總時長
        engine.$duration
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshNowPlaying() }
            }
            .store(in: &cancellables)
    }

    /// 把目前曲目 / 播放狀態 / 進度同步到鎖定畫面與控制中心。
    private func refreshNowPlaying() {
        guard let track = currentTrack ?? engine.currentTrack else {
            nowPlaying.clear()
            return
        }
        let durationMs = engine.duration > 0
            ? Int64(engine.duration * 1000)
            : Int64(track.durationMs ?? 0)
        nowPlaying.update(track: track,
                          isPlaying: isPlaying,
                          positionMs: positionMs,
                          durationMs: durationMs,
                          canSkip: queue.count > 1)
        patchNowPlayingRate()
    }

    /// NowPlayingController 固定寫入 rate 1.0/0；在此依倍速修正鎖定畫面速率，
    /// 並同步已播時間，避免系統用錯誤速率推算進度。
    private func patchNowPlayingRate() {
        let center = MPNowPlayingInfoCenter.default()
        guard var info = center.nowPlayingInfo else { return }
        let desired = isPlaying ? playbackRate : 0
        let current = (info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue
        guard current == nil || abs((current ?? 0) - desired) > 0.01 else { return }
        info[MPNowPlayingInfoPropertyPlaybackRate] = desired
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
            Double(max(0, positionMs)) / 1000.0
        center.nowPlayingInfo = info
    }

    // MARK: - Local playback
    /// 播放單曲（會切換佇列為當前歌曲，除非它已在佇列裡）
    func playTrack(_ track: Track) async {
        let generation = beginPlayIntent()
        clearSleepLocalPause()
        // Subsonic 曲目只能在本機播：串流需個人伺服器憑證，成員播不了，
        // 也不把帶 auth 的 URL 同步進房間。房間內直接擋下並說明。
        if track.channelId == SourceRegistry.subsonicId, ltw.isInRoom {
            statusMessage = "Subsonic 自建伺服器歌曲只能在本機播放，一起聽房間內無法播放（成員沒有你的伺服器憑證）；離開房間後再播"
            return
        }
        // 一起聽房間內不直接同步 spotify channel 曲目（成員播不了完整版），
        // 改走換源播放，同步換源後可在本機播放的曲目。
        if track.channelId == SourceRegistry.spotifyId, ltw.isInRoom {
            let item = SpotifyTrackItem(
                id: track.audioId, name: track.name,
                artists: track.artist.components(separatedBy: " / "),
                album: track.album, durationMs: track.durationMs,
                coverUrl: track.coverUrl, uri: "spotify:track:\(track.audioId)",
                previewUrl: track.streamUrl, externalUrl: nil)
            _ = await playSpotifyViaAlternateSource(item)
            return
        }
        if let idx = queue.firstIndex(where: { sameTrack($0, track) }) {
            currentIndex = idx
        } else {
            queue = [track]
            currentIndex = 0
        }
        let ok = await startLocal(track: track, startAtMs: 0, shouldPlay: true,
                                  generation: generation)
        if ok, isCurrentGeneration(generation), ltw.isInRoom, let t = currentTrack {
            ltw.sendSetTrack(track: t, queue: queue, currentIndex: currentIndex, positionMs: 0,
                             shouldPlay: true, repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        }
    }

    /// 離線下載用：以既有 resolve 音源鏈解析可下載串流。
    /// 只回傳使用者本來就有權播放的完整串流：試聽片段、一起聽共享連結、
    /// 本地檔案一律拒絕並說明原因（不繞付費牆）。下載本身是個人行為，
    /// 不送一起聽同步訊息。
    func resolveDownloadStream(for track: Track) async throws -> DownloadStreamInfo {
        if track.channelId == SourceRegistry.localId {
            throw DownloadFailure.message("本地音樂已在本機，不需下載")
        }
        // allowDownloadedFile: false —— 已下載時不要把本機檔案當下載來源，
        // 讓 DownloadManager 以「已下載」擋下重複下載。
        let result = await resolveStream(for: track, allowDownloadedFile: false)
        switch result {
        case .success(let audio):
            if audio.isPreview {
                throw DownloadFailure.message("僅有試聽片段，無法下載完整歌曲（需會員/購買的歌曲不提供下載）")
            }
            if audio.sourceLabel == "共享音源" {
                throw DownloadFailure.message("一起聽共享的音源連結不提供下載，請以自己的帳號播放後再下載")
            }
            if audio.url.hasPrefix("file:") {
                throw DownloadFailure.message("已匹配到本地檔案，不需下載")
            }
            // 下載走同一條最高音質解析鏈（網易雲超清母帶級聯 /
            // B站立體聲最高位元速率 / YouTube 最高位元速率原聲軌），
            // 不另設下載音質，避免下載到壓縮版。
            return DownloadStreamInfo(url: audio.url,
                                      sourceLabel: audio.sourceLabel,
                                      qualityLabel: audio.qualityLabel,
                                      isPreview: false)
        case .failure(let failure):
            throw DownloadFailure.message(failure.message)
        }
    }

    /// 內部：解析地址並載入播放（多源解析 / 自動換源 / 失敗推進均在此閉環）
    @discardableResult
    private func startLocal(track: Track, startAtMs: Int64, shouldPlay: Bool,
                            generation: Int? = nil,
                            advanceOnFailure: Bool = true) async -> Bool {
        // 沒帶世代的呼叫視為一次新的播放意圖；帶世代的呼叫（換源/切歌/
        // 遠端狀態）沿用該意圖，過期結果在解析前後各擋一次。
        let generation = generation ?? beginPlayIntent()
        guard isCurrentGeneration(generation) else { return false }
        // Spotify 換源佇列佔位：輪到這首才匹配原曲（懶匹配），
        // 匹配成功換掉佇列佔位再播實際音源；找不到原曲就跳下一首
        // 並明說，不跳 Spotify 裝置對話框、不重匹配整個歌單。
        if track.channelId == SourceRegistry.spotifyId,
           let item = spotifyPendingById[track.audioId] {
            statusMessage = "換源匹配原曲：\(item.name)…"
            guard let converted = await convertSpotifyToPlayable(item) else {
                guard isCurrentGeneration(generation) else { return false }
                spotifyPendingById[item.id] = nil
                statusMessage = "跳過找不到原曲：\(item.name) - \(item.artistText)"
                consecutivePlayFailures += 1
                if advanceOnFailure { await advanceAfterFailure(shouldPlay: shouldPlay) }
                return false
            }
            guard isCurrentGeneration(generation) else { return false }
            spotifyPendingById[item.id] = nil
            if currentTrack?.channelId == SourceRegistry.spotifyId,
               currentTrack?.audioId == item.id {
                queue[currentIndex] = converted
            } else if let idx = queue.firstIndex(where: {
                $0.channelId == SourceRegistry.spotifyId && $0.audioId == item.id
            }) {
                queue[idx] = converted
            }
            let ok = await startLocal(track: converted, startAtMs: startAtMs,
                                      shouldPlay: shouldPlay, generation: generation,
                                      advanceOnFailure: advanceOnFailure)
            if ok { prefetchSpotifyAlternateMatches(after: currentIndex) }
            return ok
        }
        refreshAttempts = 0
        let result = await resolveStream(for: track)
        if Task.isCancelled || !isCurrentGeneration(generation) { return false }
        // 解析期間佇列已被切到別首：這份音訊不再屬於當前顯示曲目，丟棄。
        if let current = currentTrack, !sameTrack(current, track) { return false }
        switch result {
        case .success(let audio):
            consecutivePlayFailures = 0
            let applied = await applyResolution(track: track, audio: audio,
                                                startAtMs: startAtMs,
                                                shouldPlay: shouldPlay,
                                                generation: generation)
            return applied
        case .failure(let failure):
            consecutivePlayFailures += 1
            activeAudioSourceLabel = nil
            activeAudioNotice = nil
            activeQualityLabel = nil
            activeQualityDowngradeReason = nil
            if failure.kind != .cancelled { statusMessage = failure.message }
            if advanceOnFailure { await advanceAfterFailure(shouldPlay: shouldPlay) }
            return false
        }
    }

    /// 把解析出的音訊流裝載到引擎：佇列裡的歌曲身份保持不變（網易雲歌曲自動換源後仍是網易雲身份，
    /// 歌詞 / 封面 / 一起聽 stableKey 不受影響，僅實際音訊來自 B 站或本地曲庫）。
    /// 回傳是否真的裝載到引擎；世代過期或當前曲目已換人時回傳 false，
    /// 不動引擎、不動顯示狀態。
    @discardableResult
    private func applyResolution(track: Track, audio: ResolvedAudio, startAtMs: Int64,
                                 shouldPlay: Bool, preserveBackup: Bool = false,
                                 generation: Int? = nil) async -> Bool {
        guard isCurrentGeneration(generation) else { return false }
        if let current = currentTrack, !sameTrack(current, track) { return false }
        var resolvedTrack = track
        // B 站曲目解析出 cid 後 stableKey 變化：同步回佇列
        if track.channelId == SourceRegistry.bilibiliId, let cid = audio.biliCid, !cid.isEmpty {
            resolvedTrack.subAudioId = cid
            resolvedTrack.stableKey = Track.makeStableKey(channelId: track.channelId,
                                                          audioId: track.audioId,
                                                          subAudioId: cid)
            if let idx = queue.firstIndex(where: { $0.channelId == track.channelId && $0.audioId == track.audioId }) {
                queue[idx].subAudioId = cid
                queue[idx].stableKey = resolvedTrack.stableKey
            }
        }
        // 網易雲原曲自動換源成功：一起聽房主在開啟共享音訊連結時把實際播放地址隨房間狀態下發，
        // 聽眾端解析失敗時可直接複用（原版 decorateListenTogetherStreamUrl / audio link fallback）。
        let key = trackKey(track)
        // 離線下載的本機檔案 URL 絕不寫進佇列/共享到房間（其他成員播不了 file://）。
        if track.channelId == SourceRegistry.neteaseId, audio.sourceLabel != nil,
           !audio.isLocalFile, !audio.url.isEmpty {
            resolvedTrack.streamUrl = audio.url
            resolvedTrack.streamUrls = [audio.url]
            let shareInRoom = ltw.isInRoom && isController && (ltw.roomState?.settings?.shareAudioLinks ?? true)
            if shareInRoom,
               let idx = queue.firstIndex(where: { $0.channelId == track.channelId && $0.audioId == track.audioId }) {
                queue[idx].streamUrl = audio.url
                queue[idx].streamUrls = [audio.url]
            }
        }
        // 實際音源身分永遠顯示，不讓 Spotify 顯示資訊蓋住真正在播的來源：
        // 自動換 B 站顯示 B 站標題；換源播放顯示網易雲/B站實際歌名-歌手。
        if let biliTitle = audio.autoBiliTitle, !biliTitle.isEmpty {
            activeAudioSourceLabel = "實際音源：B站 · \(biliTitle)"
        } else if let label = audio.sourceLabel, !label.isEmpty {
            activeAudioSourceLabel = "實際音源：\(label) · \(track.name) - \(track.artist)"
        } else if likedOriginByKey[favoriteKey(track)] != nil {
            let sourceName = track.channelId == SourceRegistry.bilibiliId ? "B站" : "網易雲"
            activeAudioSourceLabel = "實際音源：\(sourceName) · \(track.name) - \(track.artist)"
        } else {
            activeAudioSourceLabel = nil
        }
        activeAudioNotice = audio.notice
        activeQualityLabel = audio.qualityLabel
        activeQualityDowngradeReason = audio.qualityDowngradeReason
        if !preserveBackup { backupStreams[key] = audio.alternates }
        if let bvid = audio.autoBiliBvid, let cid = audio.autoBiliCid {
            activeAutoBiliCandidate[key] = (bvid: bvid, cid: cid, title: audio.autoBiliTitle ?? "")
        } else {
            activeAutoBiliCandidate[key] = nil
        }
        if audio.isLocalFile {
            // 離線播放只顯示徽標，不跳「無完整音源已換源」提示。
        } else if let label = audio.sourceLabel, !label.isEmpty {
            if let title = audio.autoBiliTitle, !title.isEmpty {
                statusMessage = "網易雲無完整音源，已自動切換到 B 站音源：\(title)"
            } else {
                statusMessage = "網易雲無完整音源，已自動切換到\(label)"
            }
        } else if let notice = audio.notice {
            statusMessage = notice
        }
        // 本機開始播放時暫停 Spotify 遠端播放，避免雙重聲音（不影響一起聽同步）
        if spotify.remotePlayback?.isPlaying == true {
            Task { try? await spotify.pauseSpotify() }
        }
        engine.play(track: resolvedTrack, url: audio.url, autoplay: false)
        let start = max(0, startAtMs)
        positionMs = start
        engine.seek(to: Double(start) / 1000.0)
        if shouldPlay {
            engine.play()
            isPlaying = true
        } else {
            engine.pause()
            isPlaying = false
        }
        // engine.play() 會把 AVPlayer rate 重置為 1.0，載入新曲後重新套用倍速
        applyPlaybackRateToEngine()
        refreshNowPlaying()
        await loadLyrics(for: resolvedTrack)
        if isCurrentGeneration(generation) {
            let idx = LyricParser.activeIndex(for: positionMs, in: lyrics)
            if idx != activeLyricIndex { activeLyricIndex = idx }
        }
        return true
    }

    func togglePlay() {
        // 淡出中手動操作：取消睡眠淡出並恢復音量，再依一般播放/暫停處理
        cancelSleepFade(restoreVolume: true)
        if sleepLocalPauseActive {
            resumeFromSleepLocalPause()
            return
        }
        guard engine.currentTrack != nil else {
            if let t = currentTrack {
                Task { await startLocal(track: t, startAtMs: 0, shouldPlay: true) }
            }
            return
        }
        engine.togglePlay()
        isPlaying = engine.isPlaying
        applyPlaybackRateToEngine()
        refreshNowPlaying()
        guard ltw.isInRoom else { return }
        let pos = Int64(engine.positionMs)
        if isPlaying {
            ltw.sendPlay(positionMs: pos, track: currentTrack, queue: queue, currentIndex: currentIndex,
                         repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        } else {
            ltw.sendPause(positionMs: pos, track: currentTrack, queue: queue, currentIndex: currentIndex,
                          repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        }
    }

    func seek(to ms: Int64) {
        clearSleepLocalPause()
        let target = max(0, ms)
        positionMs = target
        engine.seek(to: Double(target) / 1000.0)
        activeLyricIndex = LyricParser.activeIndex(for: positionMs, in: lyrics)
        refreshNowPlaying()
        guard ltw.isInRoom else { return }
        ltw.sendSeek(positionMs: target, track: currentTrack, queue: queue, currentIndex: currentIndex,
                     shouldPlay: isPlaying, repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
    }

    /// 下一首序號：預設照佇列順序 +1；只有使用者明確開啟隨機開關時
    /// 才隨機跳（舊版開關只是旗標、永遠 +1，Spotify 端隨機又沒關，
    /// 造成「不會照順序」的體感）。
    private func nextQueueIndex() -> Int {
        guard queue.count > 1 else { return currentIndex }
        if shuffleEnabled {
            var next = currentIndex
            while next == currentIndex {
                next = Int.random(in: 0..<queue.count)
            }
            return next
        }
        return (currentIndex + 1) % queue.count
    }

    func skipNext() {
        guard !queue.isEmpty else { return }
        switchToQueueIndex(nextQueueIndex())
    }

    func skipPrevious() {
        guard !queue.isEmpty else { return }
        if positionMs > 3000 {
            seek(to: 0)
            return
        }
        let prev = currentIndex > 0 ? currentIndex - 1 : queue.count - 1
        switchToQueueIndex(prev)
    }

    private func switchToQueueIndex(_ index: Int) {
        clearSleepLocalPause()
        guard index >= 0, index < queue.count else { return }
        let generation = beginPlayIntent()
        currentIndex = index
        guard let track = currentTrack else { return }
        let shouldPlay = isPlaying || ltw.isInRoom
        startTask = Task { [weak self] in
            guard let self else { return }
            let ok = await self.startLocal(track: track, startAtMs: 0,
                                           shouldPlay: shouldPlay,
                                           generation: generation)
            guard ok, self.isCurrentGeneration(generation),
                  self.ltw.isInRoom, let cur = self.currentTrack else { return }
            self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                  positionMs: 0, shouldPlay: shouldPlay,
                                  repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
        }
    }

    /// 從播放佇列指定位置開始播放（佇列面板點選）
    func playQueueIndex(_ index: Int) {
        guard index >= 0, index < queue.count, index != currentIndex else { return }
        switchToQueueIndex(index)
    }

    /// 迴圈模式：0 順序 → 1 單曲迴圈 → 2 列表迴圈
    func cycleRepeatMode() {
        repeatMode = (repeatMode + 1) % 3
        if ltw.isInRoom {
            ltw.sendPlaybackMode(repeatMode: repeatMode, shuffleEnabled: shuffleEnabled, positionMs: positionMs)
        }
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        if ltw.isInRoom {
            ltw.sendPlaybackMode(repeatMode: repeatMode, shuffleEnabled: shuffleEnabled, positionMs: positionMs)
        }
    }

    // MARK: - 播放倍速
    //
    // 倍速隻影響本機 AVPlayer。一起聽房間內「禁用」倍速（固定 1.0×）：
    // 房間以位置同步，倍速不同必然漂移並被同步 seek 拉回，與其提示
    // 可能不同步，不如在房間內明確固定 1.0×。進入房間時有效倍速重置
    // 為 1.0（不覆蓋使用者偏好），離開房間後恢復偏好倍速。

    static let playbackRateOptions: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    static func formatPlaybackRate(_ rate: Double) -> String {
        if rate.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(rate)).0×"
        }
        var text = String(format: "%.2f", rate)
        while text.hasSuffix("0") { text.removeLast() }
        return text + "×"
    }

    func setPlaybackRate(_ rate: Double) {
        guard Self.playbackRateOptions.contains(rate) else { return }
        if ltw.isInRoom, rate != 1.0 {
            statusMessage = "一起聽房間內倍速固定 1.0×，避免與成員不同步；離開房間後可調整"
            return
        }
        playbackRate = rate
        UserDefaults.standard.set(rate, forKey: "playback_rate")
        applyPlaybackRateToEngine()
        refreshNowPlaying()
        statusMessage = "播放倍速 \(Self.formatPlaybackRate(rate))"
    }

    /// 把倍速套用到 AVPlayer。暫停中設定 rate > 0 會直接續播，
    /// 因此依 isPlaying 決定寫入倍速或 0；續播路徑（togglePlay /
    /// applyResolution / 遠端狀態）都會在 engine.play() 後呼叫本方法，
    /// 因為 AVPlayer.play() 會把 rate 重置為 1.0。
    private func applyPlaybackRateToEngine() {
        guard let player = engine.avPlayerForRateControl else { return }
        player.rate = isPlaying ? Float(playbackRate) : 0
    }

    /// 引擎內部自行續播（通話/中斷結束）也會把 rate 重置為 1.0，
    /// 協調層無法攔截；以播放位置回報（每 0.25 秒）校正實際 rate 與
    /// 鎖定畫面 rate，兩者僅在不一致時才寫入。
    private func reconcilePlaybackRateAndNowPlaying() {
        if isPlaying, let player = engine.avPlayerForRateControl,
           player.timeControlStatus == .playing,
           abs(Double(player.rate) - playbackRate) > 0.01 {
            player.rate = Float(playbackRate)
        }
        patchNowPlayingRate()
    }

    /// 進入一起聽房間：有效倍速固定 1.0（保留使用者偏好於 UserDefaults）。
    private func resetPlaybackRateForRoom() {
        guard playbackRate != 1.0 else { return }
        playbackRate = 1.0
        applyPlaybackRateToEngine()
        refreshNowPlaying()
    }

    /// 離開房間：恢復使用者偏好倍速。
    private func restorePlaybackRatePreference() {
        let saved = UserDefaults.standard.object(forKey: "playback_rate") as? Double ?? 1.0
        playbackRate = Self.playbackRateOptions.contains(saved) ? saved : 1.0
        applyPlaybackRateToEngine()
        refreshNowPlaying()
    }

    // MARK: - 睡眠定時
    //
    // 純本機行為：到時淡出音量後只暫停本機，絕不送 sendPause 等同步
    // 訊息。在一起聽房間內另啟用 sleepLocalPauseActive 抑制遠端狀態
    // 把本機喚醒（房主心跳改回報虛擬進度，見 playbackProvider），
    // 其他成員不受影響；使用者手動點播放時對齊房間進度續播。

    var isSleepTimerActive: Bool {
        sleepTimerMinutes != nil || sleepAfterCurrentTrack || sleepTimerFading
    }

    /// 剩餘時間顯示（mm:ss，超過一小時 h:mm:ss）；無分鐘定時回傳 nil。
    var sleepTimerRemainingText: String? {
        guard let seconds = sleepTimerRemainingSeconds else { return nil }
        let total = max(0, seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    func setSleepTimer(minutes: Int) {
        cancelSleepFade(restoreVolume: true)
        sleepAfterCurrentTrack = false
        sleepTimerMinutes = minutes
        let end = Date().addingTimeInterval(Double(minutes) * 60)
        sleepTimerEndDate = end
        sleepTimerRemainingSeconds = minutes * 60
        sleepTimerTask?.cancel()
        sleepTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled,
                      let deadline = self.sleepTimerEndDate else { return }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    self.sleepTimerRemainingSeconds = 0
                    await self.fireSleepTimer()
                    return
                }
                self.sleepTimerRemainingSeconds = Int(ceil(remaining))
            }
        }
        statusMessage = ltw.isInRoom
            ? "睡眠定時：\(minutes) 分鐘後只暫停本機（一起聽不受影響）"
            : "睡眠定時：\(minutes) 分鐘後淡出並暫停"
    }

    func setSleepAfterCurrentTrack() {
        cancelSleepFade(restoreVolume: true)
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerEndDate = nil
        sleepTimerMinutes = nil
        sleepTimerRemainingSeconds = nil
        sleepAfterCurrentTrack = true
        statusMessage = ltw.isInRoom
            ? "睡眠定時：播完本首後只暫停本機（一起聽不受影響）"
            : "睡眠定時：播完本首後停止"
    }

    func cancelSleepTimer() {
        let wasActive = isSleepTimerActive
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerEndDate = nil
        sleepTimerMinutes = nil
        sleepTimerRemainingSeconds = nil
        sleepAfterCurrentTrack = false
        cancelSleepFade(restoreVolume: true)
        if wasActive {
            statusMessage = "已取消睡眠定時"
        }
    }

    private func fireSleepTimer() async {
        sleepTimerTask = nil
        sleepTimerEndDate = nil
        sleepTimerMinutes = nil
        sleepTimerRemainingSeconds = nil
        guard isPlaying, engine.currentTrack != nil else {
            statusMessage = "睡眠定時已到（目前未播放）"
            return
        }
        await fadeOutAndPauseLocally()
    }

    /// 約 3 秒淡出使用者音量後本機暫停，暫停後恢復原音量設定
    /// （通話降音量以倍率疊加在使用者音量上，不受影響）。
    private func fadeOutAndPauseLocally() async {
        sleepFadeGeneration += 1
        let generation = sleepFadeGeneration
        let savedVolume = engine.volume
        sleepFadeSavedVolume = savedVolume
        sleepTimerFading = true
        let steps = 15
        for step in 1...steps {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard generation == sleepFadeGeneration else { return }
            engine.setVolume(savedVolume * Float(steps - step) / Float(steps))
        }
        guard generation == sleepFadeGeneration else { return }
        sleepTimerFading = false
        sleepFadeSavedVolume = nil
        activateSleepLocalPause(endOfTrack: false)
        engine.setVolume(savedVolume)
    }

    private func cancelSleepFade(restoreVolume: Bool) {
        guard sleepTimerFading else { return }
        sleepFadeGeneration += 1
        sleepTimerFading = false
        if restoreVolume, let saved = sleepFadeSavedVolume {
            engine.setVolume(saved)
        }
        sleepFadeSavedVolume = nil
    }

    /// 睡眠到時本機暫停：不走 togglePlay、不送任何一起聽同步訊息。
    private func activateSleepLocalPause(endOfTrack: Bool) {
        sleepPausedPositionMs = positionMs
        sleepPausedAt = Date()
        sleepSuppressedRemotePositionMs = positionMs
        sleepSuppressedRemoteAt = Date()
        sleepSuppressedRemotePlaying = true
        engine.pause()
        isPlaying = false
        applyPlaybackRateToEngine()
        if ltw.isInRoom {
            sleepLocalPauseActive = true
            statusMessage = endOfTrack
                ? "本首已播完，已暫停本機播放；一起聽房間未受影響，點播放可續播並對齊房間"
                : "睡眠定時已到，已暫停本機播放；一起聽房間未受影響，其他成員仍在播放，點播放可續播並對齊房間"
        } else {
            statusMessage = endOfTrack ? "本首已播完，睡眠定時停止播放" : "睡眠定時已到，已暫停播放"
        }
        refreshNowPlaying()
    }

    private func clearSleepLocalPause() {
        guard sleepLocalPauseActive || sleepPausedAt != nil else { return }
        sleepLocalPauseActive = false
        sleepPausedAt = nil
        sleepSuppressedRemotePositionMs = nil
        sleepSuppressedRemoteAt = nil
        sleepSuppressedRemotePlaying = false
    }

    /// 房間虛擬進度：本機睡眠暫停期間，房間應推進到的位置。
    private func sleepVirtualPositionMs() -> Int64 {
        guard sleepSuppressedRemotePlaying else {
            return sleepSuppressedRemotePositionMs ?? sleepPausedPositionMs
        }
        guard let at = sleepPausedAt else { return sleepPausedPositionMs }
        let elapsed = max(0, Date().timeIntervalSince(at))
        return sleepPausedPositionMs + Int64(elapsed * 1000)
    }

    /// 睡眠本機暫停後手動點播放：對齊房間進度續播。
    /// 聽眾只在本機續播、不送同步訊息；房主續播屬手動操作，照常送
    /// sendPlay（成員本來就在播，僅校正位置）。
    private func resumeFromSleepLocalPause() {
        let wasController = isController
        let virtual = sleepVirtualPositionMs()
        let pausedPosition = sleepPausedPositionMs
        let remotePosition = sleepSuppressedRemotePositionMs
        let remoteAt = sleepSuppressedRemoteAt
        let remotePlaying = sleepSuppressedRemotePlaying
        clearSleepLocalPause()
        guard let track = currentTrack else { return }

        if wasController {
            let duration = Int64(track.durationMs ?? 0)
            if remotePlaying, duration > 0, virtual >= duration, queue.count > 1 {
                // 睡眠期間房間虛擬進度已越過本首：切下一首並同步
                switchToQueueIndex((currentIndex + 1) % queue.count)
                return
            }
            var target = remotePlaying ? virtual : (remotePosition ?? pausedPosition)
            if duration > 0 {
                target = min(target, max(0, duration - 1000))
            }
            if engine.currentTrack?.stableKey != track.stableKey
                || engine.currentTrack?.audioId != track.audioId {
                // 睡眠期間成員已切歌：載入目前曲目並同步（手動續播）
                let generation = beginPlayIntent()
                startTask = Task { [weak self] in
                    guard let self else { return }
                    let ok = await self.startLocal(track: track, startAtMs: target,
                                                   shouldPlay: true, generation: generation)
                    guard ok, self.isCurrentGeneration(generation),
                          self.ltw.isInRoom, let cur = self.currentTrack else { return }
                    self.ltw.sendSetTrack(track: cur, queue: self.queue,
                                          currentIndex: self.currentIndex,
                                          positionMs: target, shouldPlay: true,
                                          repeatMode: self.repeatMode,
                                          shuffleEnabled: self.shuffleEnabled)
                }
                statusMessage = "已續播並對齊一起聽進度"
                return
            }
            positionMs = target
            engine.seek(to: Double(target) / 1000.0)
            engine.play()
            isPlaying = true
            applyPlaybackRateToEngine()
            refreshNowPlaying()
            if ltw.isInRoom {
                ltw.sendPlay(positionMs: target, track: track, queue: queue,
                             currentIndex: currentIndex, repeatMode: repeatMode,
                             shuffleEnabled: shuffleEnabled)
            }
            statusMessage = "已續播並對齊一起聽進度"
            return
        }

        var target = remotePosition ?? virtual
        if remotePlaying, let remoteAt {
            target += Int64(max(0, Date().timeIntervalSince(remoteAt)) * 1000)
        }
        if engine.currentTrack?.stableKey == track.stableKey,
           engine.currentTrack?.audioId == track.audioId {
            positionMs = target
            engine.seek(to: Double(target) / 1000.0)
            if remotePlaying {
                engine.play()
                isPlaying = true
            } else {
                engine.pause()
                isPlaying = false
            }
            applyPlaybackRateToEngine()
            refreshNowPlaying()
        } else {
            // 睡眠期間房間已切歌：載入目前曲目並對齊進度（不送同步訊息）
            let generation = beginPlayIntent()
            startTask = Task { [weak self] in
                guard let self else { return }
                await self.startLocal(track: track, startAtMs: target,
                                      shouldPlay: remotePlaying, generation: generation)
            }
        }
        statusMessage = remotePlaying
            ? "已續播並對齊一起聽進度"
            : "已對齊一起聽進度（房間目前暫停）"
    }

    // MARK: - 下一首播放 / 加入佇列

    /// 插入到目前曲目之後，下一首播放。佇列為空時直接播放該曲。
    func playNext(_ track: Track) {
        insertIntoQueue(track, playNext: true)
    }

    /// 加入佇列尾端。佇列為空時直接播放該曲。
    func enqueue(_ track: Track) {
        insertIntoQueue(track, playNext: false)
    }

    private func insertIntoQueue(_ track: Track, playNext: Bool) {
        if track.channelId == SourceRegistry.subsonicId, ltw.isInRoom {
            statusMessage = "Subsonic 自建伺服器歌曲只能在本機播放，一起聽房間內無法加入佇列"
            return
        }
        if track.channelId == SourceRegistry.spotifyId {
            // Spotify 曲目先換源成可本機播放曲目再入列（一起聽成員也才能播）
            let item = SpotifyTrackItem(
                id: track.audioId, name: track.name,
                artists: track.artist.components(separatedBy: " / "),
                album: track.album, durationMs: track.durationMs,
                coverUrl: track.coverUrl, uri: "spotify:track:\(track.audioId)",
                previewUrl: track.streamUrl, externalUrl: nil)
            Task { [weak self] in
                guard let self else { return }
                guard let playable = await self.convertSpotifyToPlayable(item) else {
                    self.statusMessage = "換源失敗，無法加入佇列：\(track.name)"
                    return
                }
                self.insertResolvedIntoQueue(playable, playNext: playNext)
            }
            return
        }
        insertResolvedIntoQueue(track, playNext: playNext)
    }

    private func insertResolvedIntoQueue(_ track: Track, playNext: Bool) {
        guard !queue.isEmpty else {
            Task { await playTrack(track) }
            return
        }
        if playNext {
            queue.insert(track, at: min(currentIndex + 1, queue.count))
        } else {
            queue.append(track)
        }
        statusMessage = playNext
            ? "已加入下一首播放：\(track.name)"
            : "已加入佇列：\(track.name)"
        // 一起聽：同步新佇列給成員（SET_QUEUE，不觸發切歌）；
        // 睡眠本機暫停期間不同步，避免把本機暫停狀態送進房間。
        if ltw.isInRoom, !sleepLocalPauseActive {
            ltw.sendSetQueue(queue: queue, currentIndex: currentIndex,
                             positionMs: positionMs, shouldPlay: isPlaying,
                             repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        }
    }

    // MARK: - 我喜歡的歌單（愛心收藏）
    //
    // 本地收藏一定存（UserDefaults，重開 App 還在，媒體庫可見可播）；
    // 帳號同步：網易雲 /radio/like、Spotify PUT/DELETE /me/tracks。
    // 跨來源同步開啟時（預設），非原來源的已連結帳號也會以歌名+歌手
    // 搜尋匹配同一首歌後同步（播網易雲版按愛心也會進 Spotify 最愛，
    // 反之亦然）；匹配不到不亂加。同步失敗只提示，不影響本地收藏。
    // 一起聽房間內點愛心隻影響自己的收藏，不送任何同步訊息給房間。
    // 換源播放以原曲（Spotify）為準。

    private func favoriteKey(_ track: Track) -> String {
        "\(track.channelId):\(track.audioId)"
    }

    /// 留言區用的網易雲原曲 id：換源播放（網易雲原曲自動切 B 站/本地音源、
    /// Spotify 換源成網易雲曲目）時曲目身份仍是網易雲，直接用 audioId；
    /// 顯示曲目與原曲對映任一為網易雲就用它。非網易雲且無對映回 nil，
    /// 留言區顯示不支援提示（不以搜尋猜測匹配，避免留言串到別首歌）。
    var currentNeteaseSongIdForComments: String? {
        guard let track = currentTrack else { return nil }
        for candidate in [originTrack(for: track), track]
        where candidate.channelId == SourceRegistry.neteaseId {
            let id = candidate.audioId.trimmingCharacters(in: .whitespaces)
            if let value = Int64(id), value > 0 { return id }
        }
        return nil
    }

    /// 顯示曲目的原曲（Spotify 換源播放時回傳 Spotify 原曲，否則本身）。
    private func originTrack(for displayed: Track) -> Track {
        likedOriginByKey[favoriteKey(displayed)] ?? displayed
    }

    func isLiked(_ displayed: Track) -> Bool {
        let key = favoriteKey(originTrack(for: displayed))
        return likedTracks.contains { favoriteKey($0) == key }
    }

    var isCurrentLiked: Bool {
        guard let track = currentTrack else { return false }
        return isLiked(track)
    }

    func toggleLikeCurrent() {
        guard let track = currentTrack else { return }
        toggleLike(track)
    }

    /// 愛心切換：本地立即生效並持久化，來源同步在背景進行。
    func toggleLike(_ displayed: Track) {
        let origin = originTrack(for: displayed)
        let key = favoriteKey(origin)
        let nowLiked: Bool
        if likedTracks.contains(where: { favoriteKey($0) == key }) {
            likedTracks.removeAll { favoriteKey($0) == key }
            nowLiked = false
            statusMessage = "已從我喜歡的歌單移除"
        } else {
            var saved = origin
            // 串流 URL 會過期，不存；播放時重新解析（本地曲目靠 mediaUri）
            saved.streamUrl = nil
            saved.streamUrls = nil
            likedTracks.insert(saved, at: 0)
            nowLiked = true
            statusMessage = "已加入我喜歡的歌單"
        }
        persistLikedTracks()
        syncLikeToSource(origin: origin, liked: nowLiked)
    }

    private func persistLikedTracks() {
        if let data = try? JSONEncoder().encode(likedTracks) {
            UserDefaults.standard.set(data, forKey: "liked_tracks")
        }
    }

    private func persistLikedOriginMap() {
        if let data = try? JSONEncoder().encode(likedOriginByKey) {
            UserDefaults.standard.set(data, forKey: "liked_origin_map_v2_exact")
        }
    }

    /// Spotify 同步失敗提示：包含實際 HTTP 狀態與 Spotify message；
    /// 403 明確指向重新授權，不要只給模糊提示。
    private func spotifySyncFailureMessage(action: String, error: Error) -> String {
        if let spotifyError = error as? SpotifyError, spotifyError.isForbidden {
            let detail = spotifyError.apiMessage ?? "Forbidden"
            return "本地收藏已更新，但\(action)失敗（HTTP 403：\(detail)）。許可權不足，請到設定頁重新授權 Spotify"
        }
        return "本地收藏已更新，但\(action)失敗：\(error.localizedDescription)"
    }

    /// 單一帳號的愛心同步結果，用來組合成一句講清楚去向的提示。
    private enum LikeSyncOutcome {
        case synced(label: String)
        case notFound(label: String, searchTitle: String)
        case failed(message: String)
    }

    /// 同步到已連結帳號；失敗只提示，本地收藏不受影響。
    /// - 原來源帳號照舊直接同步（網易雲歌→網易雲、Spotify 歌→Spotify）。
    /// - 跨來源同步開啟時，另一個已連結帳號也會以歌名+歌手搜尋匹配
    ///   同一首歌後同步（B站/YouTube/本地/Subsonic 歌曲兩個帳號都匹配）。
    /// - 未連結的帳號完全不提，不每次騷擾；兩個都未連結時只顯示本機收藏。
    /// 一起聽不受影響：這裡只動自己的帳號，不送任何房間同步訊息。
    private func syncLikeToSource(origin: Track, liked: Bool) {
        let crossEnabled = crossSourceLikeSyncEnabled
        let syncNetease = netease.isLoggedIn
            && (origin.channelId == SourceRegistry.neteaseId || crossEnabled)
        let syncSpotify = spotify.isConnected
            && (origin.channelId == SourceRegistry.spotifyId || crossEnabled)

        guard syncNetease || syncSpotify else {
            // 沒有可同步的帳號（未連結，或跨來源同步關閉且非原來源）：
            // 只講本機結果，不提示去登入/連結。
            statusMessage = liked ? "已加入我喜歡的歌單（本機）" : "已從我喜歡的歌單移除（本機）"
            return
        }

        likeSyncGeneration += 1
        let generation = likeSyncGeneration
        Task { [weak self] in
            guard let self else { return }
            var outcomes: [LikeSyncOutcome] = []
            if syncNetease {
                outcomes.append(await syncLikeToNetease(origin: origin, liked: liked))
            }
            if syncSpotify {
                outcomes.append(await syncLikeToSpotify(origin: origin, liked: liked))
            }
            guard generation == likeSyncGeneration else { return }
            statusMessage = Self.likeSyncMessage(outcomes: outcomes, liked: liked)
        }
    }

    /// 把各帳號結果組合成一句提示，講清楚同步到哪些帳號。
    private static func likeSyncMessage(outcomes: [LikeSyncOutcome], liked: Bool) -> String {
        var synced: [String] = []
        var notes: [String] = []
        for outcome in outcomes {
            switch outcome {
            case .synced(let label):
                synced.append(label)
            case .notFound(let label, let searchTitle):
                notes.append("\(label)找不到對應歌曲（搜尋「\(searchTitle)」），未同步")
            case .failed(let message):
                notes.append(message)
            }
        }
        var parts: [String] = []
        if !synced.isEmpty {
            parts.append(liked
                ? "已同步到\(synced.joined(separator: "＋"))"
                : "已從\(synced.joined(separator: "＋"))移除")
        } else {
            parts.append(liked ? "已加入我喜歡（本機）" : "已從我喜歡移除（本機）")
        }
        parts.append(contentsOf: notes)
        return parts.joined(separator: "；")
    }

    /// 把本地「我喜歡」全部重新同步到 Spotify「已按讚的歌曲」。
    /// 解決舊版按過愛心、當時因許可權不足/匹配不到只存本機的歌：
    /// 那些歌愛心已是紅色，再按一次反而是取消收藏，永遠補不進
    /// Spotify；這個入口不切換收藏狀態，只補同步，結果逐首彙總提示。
    func resyncLikedToSpotify() {
        guard spotify.isConnected else {
            statusMessage = "尚未連結 Spotify，無法同步本地最愛"
            return
        }
        guard !isResyncingLikedToSpotify else { return }
        var seen = Set<String>()
        let tracks = likedTracks.filter { seen.insert(favoriteKey($0)).inserted }
        guard !tracks.isEmpty else {
            statusMessage = "本地最愛是空的，沒有可同步的歌曲"
            return
        }
        isResyncingLikedToSpotify = true
        statusMessage = "正在同步本地最愛到 Spotify（\(tracks.count) 首）…"
        Task { [weak self] in
            guard let self else { return }
            var synced = 0
            var notFound: [String] = []
            var firstFailure: String?
            for track in tracks {
                switch await syncLikeToSpotify(origin: track, liked: true) {
                case .synced:
                    synced += 1
                case .notFound(_, let searchTitle):
                    notFound.append(searchTitle)
                case .failed(let message):
                    if firstFailure == nil { firstFailure = message }
                }
            }
            isResyncingLikedToSpotify = false
            var parts = ["本地最愛同步 Spotify 完成：成功 \(synced)/\(tracks.count) 首"]
            if !notFound.isEmpty {
                parts.append("找不到對應歌曲 \(notFound.count) 首（\(notFound.prefix(3).joined(separator: "、"))）")
            }
            if let firstFailure {
                parts.append(firstFailure)
            }
            statusMessage = parts.joined(separator: "；")
        }
    }

    /// 同步到網易雲「我喜歡的音樂」：原曲直接用 id，非網易雲歌曲先匹配。
    private func syncLikeToNetease(origin: Track, liked: Bool) async -> LikeSyncOutcome {
        let label = "網易雲「我喜歡的音樂」"
        let songId: String
        if origin.channelId == SourceRegistry.neteaseId {
            songId = origin.audioId
        } else if let matched = await matchedNeteaseSongId(for: origin) {
            songId = matched
        } else {
            return .notFound(label: "網易雲", searchTitle: origin.name)
        }
        do {
            try await netease.setLiked(songId: songId, like: liked)
            return .synced(label: label)
        } catch {
            return .failed(message: "同步到網易雲失敗：\(error.localizedDescription)")
        }
    }

    /// 同步到 Spotify「已按讚的歌曲」：原曲直接用 id，非 Spotify 歌曲先匹配。
    private func syncLikeToSpotify(origin: Track, liked: Bool) async -> LikeSyncOutcome {
        let label = "Spotify「已按讚的歌曲」"
        let trackId: String
        if origin.channelId == SourceRegistry.spotifyId {
            trackId = origin.audioId
        } else if let matched = await matchedSpotifyTrackId(for: origin) {
            trackId = matched
        } else {
            return .notFound(label: "Spotify", searchTitle: origin.name)
        }
        do {
            try await spotify.setSavedTrack(id: trackId, saved: liked)
            return .synced(label: label)
        } catch {
            if let spotifyError = error as? SpotifyError, spotifyError.isForbidden {
                let detail = spotifyError.apiMessage ?? "Forbidden"
                return .failed(message: "同步到 Spotify 失敗（HTTP 403：\(detail)），許可權不足，請到設定頁重新授權 Spotify")
            }
            return .failed(message: "同步到 Spotify 失敗：\(error.localizedDescription)")
        }
    }

    // MARK: - 跨來源匹配（歌名+歌手搜尋，評分門檻比照換源匹配）

    private func persistLikeMatchCache() {
        if let data = try? JSONEncoder().encode(likeMatchCache) {
            UserDefaults.standard.set(data, forKey: "like_match_cache_v2_exact")
        }
    }

    /// 記錄成功匹配，並順手寫入反向對映：之後播另一來源版本按愛心
    /// 也能直接命中快取，不必重搜。
    private func recordLikeMatch(origin: Track, targetChannelId: String, targetId: String) {
        likeMatchCache["\(favoriteKey(origin))->\(targetChannelId)"] = targetId
        if origin.channelId == SourceRegistry.spotifyId
            || origin.channelId == SourceRegistry.neteaseId {
            likeMatchCache["\(targetChannelId):\(targetId)->\(origin.channelId)"] = origin.audioId
        }
        persistLikeMatchCache()
    }

    /// 非網易雲歌曲 → 網易雲 song id。先查快取，再搜尋匹配
    /// （與換源同一套原曲硬門檻：歌名全等/核心全等 + 歌手命中 +
    /// 時長差 ≤8 秒 + 非變體版；不符合回 nil 不亂加）。
    private func matchedNeteaseSongId(for origin: Track) async -> String? {
        let cacheKey = "\(favoriteKey(origin))->\(SourceRegistry.neteaseId)"
        if let cached = likeMatchCache[cacheKey], !cached.isEmpty { return cached }
        let song = await matchNeteaseSong(name: origin.name, artist: origin.artist,
                                          durationMs: origin.durationMs,
                                          album: origin.album)
        guard let song else { return nil }
        recordLikeMatch(origin: origin, targetChannelId: SourceRegistry.neteaseId,
                        targetId: song.idString)
        return song.idString
    }

    /// 非 Spotify 歌曲 → Spotify track id。先查快取，再以多組關鍵字
    /// 搜尋（歌名+歌手、去字尾歌名+歌手、只歌名、簡繁變體，
    /// search limit 上限 10），彙整去重後統一套原曲硬門檻：
    /// 歌名全等/核心全等、歌手必須命中、時長差 ≤8 秒、非變體版。
    /// 舊版「歌名包含 45 + 時長接近」就能過，翻唱/鋼琴版會被加進最愛。
    private func matchedSpotifyTrackId(for origin: Track) async -> String? {
        let cacheKey = "\(favoriteKey(origin))->\(SourceRegistry.spotifyId)"
        if let cached = likeMatchCache[cacheKey], !cached.isEmpty { return cached }
        var seenIds: Set<String> = []
        var candidates: [SpotifyTrackItem] = []
        for keyword in Self.matchQueries(name: origin.name, artist: origin.artist) {
            if let items = try? await spotify.searchTracks(keyword: keyword, limit: 10) {
                for item in items where seenIds.insert(item.id).inserted {
                    candidates.append(item)
                }
            }
            // 已有幾乎不可能被超越的原曲候選（全等歌名+歌手+時長差≤2秒）
            // 才提前結束；變體版已被硬拒絕，不會靠早停被選中。
            if candidates.contains(where: {
                let r = Self.spotifyMatchScore(item: $0, origin: origin)
                return r.isExactOriginal && r.titleScore >= 60
                    && (r.durationDiffSec ?? Int.max) <= 2
            }) {
                break
            }
        }
        let scored = candidates.map { item in
            (item: item, result: Self.spotifyMatchScore(item: item, origin: origin))
        }.filter { $0.result.isExactOriginal }
        guard let best = scored.max(by: { $0.result.score < $1.result.score }) else {
            return nil
        }
        recordLikeMatch(origin: origin, targetChannelId: SourceRegistry.spotifyId,
                        targetId: best.item.id)
        return best.item.id
    }

    private struct MatchScore {
        var score: Int
        var titleScore: Int
        var artistHit: Bool
        var durationDiffSec: Int?
        /// 是否通過原曲硬門檻（歌名全等/核心全等 + 歌手命中 +
        /// 時長差 ≤8 秒 + 非變體版）。換源/愛心同步只接受 true。
        var isExactOriginal: Bool
    }

    /// 原曲硬門檻共用判定。時長任一邊缺失時，只接受歌名全等 + 歌手命中
    /// （核心全等但時長未知不夠確定，寧可失敗也不播錯版）。
    private static func exactOriginal(titleScore: Int, artistHit: Bool,
                                      durationDiffSec: Int?,
                                      variantMismatch: Bool) -> Bool {
        guard !variantMismatch, artistHit else { return false }
        if let diff = durationDiffSec {
            return titleScore >= 55 && diff <= 8
        }
        return titleScore >= 60
    }

    private static func spotifyMatchScore(item: SpotifyTrackItem, origin: Track) -> MatchScore {
        let titleScore = titleMatchScore(candidate: item.name, target: origin.name)
        var score = titleScore
        let artistHit = artistMatches(originArtist: origin.artist,
                                      candidateArtists: item.artists)
        if artistHit { score += 30 }
        let variantMismatch = AutoSourceSwitch.isVariantMismatch(
            candidateText: item.name, originalTitle: origin.name)
        if variantMismatch { score += AutoSourceSwitch.rejectedScore }
        if let album = item.album, let originAlbum = origin.album,
           normalizeForMatch(album) == normalizeForMatch(originAlbum),
           !normalizeForMatch(album).isEmpty {
            score += 10
        }
        let duration = durationMatchScore(originDurationMs: origin.durationMs,
                                          candidateDurationMs: item.durationMs)
        score += duration.score
        return MatchScore(score: score, titleScore: titleScore,
                          artistHit: artistHit, durationDiffSec: duration.diffSec,
                          isExactOriginal: exactOriginal(
                            titleScore: titleScore, artistHit: artistHit,
                            durationDiffSec: duration.diffSec,
                            variantMismatch: variantMismatch))
    }

    /// 多組搜尋關鍵字：原歌名+歌手、去字尾歌名+歌手、去字尾歌名、
    /// 原歌名，再加簡體/繁體變體（網易雲多簡體、Spotify 臺灣曲庫
    /// 多繁體，歌手/歌名用字不同時靠變體提高召回）。去重、上限 6 組。
    private static func matchQueries(name: String, artist: String) -> [String] {
        let firstArtist = firstArtistName(artist)
        let core = coreTitleForMatch(name)
        var queries: [String] = []
        func add(_ query: String) {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !queries.contains(trimmed) { queries.append(trimmed) }
        }
        if !firstArtist.isEmpty {
            add("\(name) \(firstArtist)")
            add("\(core) \(firstArtist)")
            for alias in AutoSourceSwitch.artistAliases(for: firstArtist)
            where alias != firstArtist {
                add("\(core) \(alias)")
            }
        }
        add(core)
        add(name)
        if !firstArtist.isEmpty {
            add(chineseVariant("\(core) \(firstArtist)", transform: "Hans-Hant"))
            add(chineseVariant("\(core) \(firstArtist)", transform: "Hant-Hans"))
        }
        add(chineseVariant(core, transform: "Hans-Hant"))
        add(chineseVariant(core, transform: "Hant-Hans"))
        return Array(queries.prefix(8))
    }

    private static func chineseVariant(_ text: String, transform: String) -> String {
        applyICUTransform(text, transform: transform)
    }

    /// ICU 轉換（Hans-Hant 簡轉繁、Hant-Hans 繁轉簡、
    /// Fullwidth-Halfwidth 全半形、Latin-ASCII 去重音）。
    private static func applyICUTransform(_ text: String, transform: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, transform as CFString, false)
        return mutable as String
    }

    /// 去掉歌名字尾：括號內容（Live/Remix/feat. 等）、feat. 之後、
    /// 「 - Live/Version/Remaster」等版本尾段，留下核心歌名供搜尋與比對。
    private static func coreTitleForMatch(_ title: String) -> String {
        var result = title.trimmingCharacters(in: .whitespaces)
        for marker in [" feat.", " feat ", " ft.", " ft ", " featuring "] {
            if let range = result.range(of: marker, options: .caseInsensitive) {
                result = String(result[..<range.lowerBound])
                break
            }
        }
        if let regex = try? NSRegularExpression(
            pattern: "\\s*[\\(\\[\\{（【][^\\)\\]\\}）】]*[\\)\\]\\}）】]") {
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: " ")
        }
        let versionKeywords = ["live", "remix", "version", "remaster", "acoustic",
                               "instrumental", "demo", "piano", "cover", "現場", "现场",
                               "伴奏", "純音樂", "纯音乐", "鋼琴", "钢琴", "翻唱"]
        for separator in [" - ", " – ", " — "] {
            if let range = result.range(of: separator, options: .backwards) {
                let suffix = result[range.upperBound...].lowercased()
                if versionKeywords.contains(where: { suffix.contains($0) }) {
                    result = String(result[..<range.lowerBound])
                }
                break
            }
        }
        result = result.trimmingCharacters(in: CharacterSet.whitespaces
            .union(CharacterSet(charactersIn: "-–—·•")))
        return result.isEmpty ? title : result
    }

    /// 歌名相似度分：全等 60、去字尾全等 55、核心互含 45、全文互含 40。
    /// 正規化含簡繁/全半形/去重音，簡體歌名能對上繁體曲庫。
    private static func titleMatchScore(candidate: String, target: String) -> Int {
        let candidateFull = normalizeForMatch(candidate)
        let targetFull = normalizeForMatch(target)
        guard !candidateFull.isEmpty, !targetFull.isEmpty else { return 0 }
        if candidateFull == targetFull { return 60 }
        let candidateCore = normalizeForMatch(coreTitleForMatch(candidate))
        let targetCore = normalizeForMatch(coreTitleForMatch(target))
        if !candidateCore.isEmpty, candidateCore == targetCore { return 55 }
        let shorterCore = min(candidateCore.count, targetCore.count)
        if shorterCore >= 2,
           candidateCore.contains(targetCore) || targetCore.contains(candidateCore) {
            return 45
        }
        let shorterFull = min(candidateFull.count, targetFull.count)
        if shorterFull >= 2,
           candidateFull.contains(targetFull) || targetFull.contains(candidateFull) {
            return 40
        }
        return 0
    }

    /// 時長接近分：差 ≤2 秒 20、≤5 秒 15、≤8 秒 10、≤15 秒 5，
    /// 差 >30 秒扣 10、>45 秒扣 20（不同版本/翻唱通常差更多）。
    private static func durationMatchScore(originDurationMs: Int?,
                                           candidateDurationMs: Int?)
        -> (score: Int, diffSec: Int?) {
        guard let originDurationMs, let candidateDurationMs else { return (0, nil) }
        let diffSec = abs(originDurationMs - candidateDurationMs) / 1000
        switch diffSec {
        case ...2: return (20, diffSec)
        case ...5: return (15, diffSec)
        case ...8: return (10, diffSec)
        case ...15: return (5, diffSec)
        case 46...: return (-20, diffSec)
        case 31...: return (-10, diffSec)
        default: return (0, diffSec)
        }
    }

    /// 歌手欄位拆成多位（分隔符涵蓋各來源格式：/ ／ 、 & ， | · •，
    /// 以及 feat./ft./featuring 之後的客串歌手）。
    private static func splitArtistNames(_ artist: String) -> [String] {
        let separators = CharacterSet(charactersIn: "/／、,&，|·•×✕")
        return artist.components(separatedBy: separators).flatMap { part -> [String] in
            var names = [part]
            for marker in [" feat.", " feat ", " ft.", " ft ", " featuring "] {
                names = names.flatMap { name -> [String] in
                    guard let range = name.range(of: marker, options: .caseInsensitive)
                    else { return [name] }
                    return [String(name[..<range.lowerBound]),
                            String(name[range.upperBound...])]
                }
            }
            return names
        }
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    }

    /// 歌手欄位取第一位（搜尋關鍵字用）。
    private static func firstArtistName(_ artist: String) -> String {
        splitArtistNames(artist).first ?? artist.trimmingCharacters(in: .whitespaces)
    }

    /// 任一原歌手名與候選歌手名正規化（簡繁/全半形/去重音）後全等即命中；
    /// 互相包含只在較短一方 ≥4 字時算（避免 "Lin" 命中 "Linda" 這種誤配，
    /// 也容忍 "The Beatles" / "Beatles" 之類前後綴差異）。
    private static func artistMatches(originArtist: String, candidateArtists: [String]) -> Bool {
        // 歌手別名展開（EggPlantEgg = 茄子蛋、Jay Chou = 周杰倫…）：
        // Spotify 英文名對網易雲/Spotify 中文名才命中得了。
        let originNames = splitArtistNames(originArtist)
            .flatMap { AutoSourceSwitch.artistAliases(for: $0) }
            .map { normalizeForMatch($0) }
            .filter { $0.count >= 2 }
        guard !originNames.isEmpty else { return false }
        let candidateNames = candidateArtists
            .flatMap { splitArtistNames($0) }
            .map { normalizeForMatch($0) }
            .filter { !$0.isEmpty }
        return originNames.contains { originName in
            candidateNames.contains { candidate in
                if candidate == originName { return true }
                let shorter = min(candidate.count, originName.count)
                return shorter >= 4
                    && (candidate.contains(originName) || originName.contains(candidate))
            }
        }
    }

    /// 播放「我喜歡的歌單」：Spotify 曲目逐首換源成可本機播放的曲目，
    /// 其餘來源原樣入列；一起聽房間內同步換源後佇列，成員都能播。
    func playLikedTracks(startAt index: Int = 0) async {
        await playTrackList(likedTracks, startAt: index,
                            failureMessage: "我喜歡的歌單暫時無法播放（換源失敗）")
    }

    /// 播放一批 Track（Subsonic 專輯等外部清單用；佇列取代為整批）。
    func playTracks(_ tracks: [Track], startAt index: Int = 0) async {
        await playTrackList(tracks, startAt: index,
                            failureMessage: "暫時無法播放這批歌曲")
    }

    /// 播放一批 Track（我喜歡 / 本地自建歌單共用）：Spotify 曲目逐首
    /// 換源成可本機播放的曲目，其餘來源原樣入列；一起聽同步換源後佇列。
    private func playTrackList(_ tracks: [Track], startAt index: Int,
                               failureMessage: String) async {
        let listGeneration = beginPlayIntent()
        shuffleEnabled = false
        clearSleepLocalPause()
        guard !tracks.isEmpty else { return }
        // 一起聽房間內剔除 Subsonic 曲目（成員沒有個人伺服器憑證，播不了）
        var tracks = tracks
        var index = index
        if ltw.isInRoom, tracks.contains(where: { $0.channelId == SourceRegistry.subsonicId }) {
            let removedBefore = tracks[..<min(max(0, index), tracks.count)]
                .filter { $0.channelId == SourceRegistry.subsonicId }.count
            tracks = tracks.filter { $0.channelId != SourceRegistry.subsonicId }
            index = max(0, index - removedBefore)
            statusMessage = "一起聽房間內已跳過 Subsonic 歌曲（只能在本機播放）"
            guard !tracks.isEmpty else { return }
        }
        var converted: [Track] = []
        var skippedNames: [String] = []
        var startConvertedIndex: Int?
        for (i, track) in tracks.enumerated() {
            guard isCurrentGeneration(listGeneration) else { return }
            if track.channelId == SourceRegistry.spotifyId {
                let item = SpotifyTrackItem(
                    id: track.audioId, name: track.name,
                    artists: track.artist.components(separatedBy: " / "),
                    album: track.album, durationMs: track.durationMs,
                    coverUrl: track.coverUrl, uri: "spotify:track:\(track.audioId)",
                    previewUrl: track.streamUrl, externalUrl: nil)
                if let playable = await convertSpotifyToPlayable(item) {
                    if i >= index, startConvertedIndex == nil {
                        startConvertedIndex = converted.count
                    }
                    converted.append(playable)
                } else {
                    skippedNames.append(track.name)
                }
            } else {
                if i >= index, startConvertedIndex == nil {
                    startConvertedIndex = converted.count
                }
                converted.append(track)
            }
        }
        guard isCurrentGeneration(listGeneration) else { return }
        guard !converted.isEmpty else {
            statusMessage = failureMessage
            return
        }
        if !skippedNames.isEmpty {
            let shown = skippedNames.prefix(3).joined(separator: "、")
            statusMessage = "照順序播放，跳過 \(skippedNames.count) 首找不到原曲：\(shown)\(skippedNames.count > 3 ? "…" : "")"
        }
        queue = converted
        currentIndex = min(startConvertedIndex ?? 0, queue.count - 1)
        guard let track = currentTrack else { return }
        let generation = listGeneration
        startTask = Task { [weak self] in
            guard let self else { return }
            let ok = await self.startLocal(track: track, startAtMs: 0, shouldPlay: true,
                                           generation: generation)
            guard ok, self.isCurrentGeneration(generation),
                  self.ltw.isInRoom, let cur = self.currentTrack else { return }
            self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                  positionMs: 0, shouldPlay: true,
                                  repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
        }
    }

    // MARK: - 收藏歌單
    //
    // 本地收藏一定存（UserDefaults）；來源支援時同步：
    // 網易雲 weapi /playlist/subscribe、Spotify PUT/DELETE
    // /playlists/{id}/followers。同步失敗只提示，不影響本地收藏。
    // 一起聽不涉入：收藏是個人帳號行為，不同步房間。

    func isFavoritePlaylist(source: String, playlistId: String) -> Bool {
        favoritePlaylists.contains { $0.source == source && $0.playlistId == playlistId }
    }

    func toggleFavoritePlaylist(_ favorite: FavoritePlaylist) {
        let nowFavorite: Bool
        if isFavoritePlaylist(source: favorite.source, playlistId: favorite.playlistId) {
            favoritePlaylists.removeAll {
                $0.source == favorite.source && $0.playlistId == favorite.playlistId
            }
            nowFavorite = false
            statusMessage = "已取消收藏歌單"
        } else {
            favoritePlaylists.insert(favorite, at: 0)
            nowFavorite = true
            statusMessage = "已收藏歌單"
        }
        if let data = try? JSONEncoder().encode(favoritePlaylists) {
            UserDefaults.standard.set(data, forKey: "favorite_playlists")
        }
        syncFavoritePlaylist(favorite, favorite: nowFavorite)
    }

    private func syncFavoritePlaylist(_ favorite: FavoritePlaylist, favorite nowFavorite: Bool) {
        switch favorite.source {
        case SourceRegistry.neteaseId:
            guard let pid = Int64(favorite.playlistId) else {
                statusMessage = "已收藏歌單（本機）；歌單 id 無效，未同步到網易雲"
                return
            }
            guard netease.isLoggedIn else {
                statusMessage = nowFavorite
                    ? "已收藏歌單（本機）；登入網易雲後可同步到網易雲帳號，不會同步到 Spotify"
                    : "已取消收藏歌單（本機）；尚未登入網易雲，未同步取消"
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await netease.subscribePlaylist(id: pid, subscribe: nowFavorite)
                    statusMessage = nowFavorite
                        ? "已同步收藏到網易雲帳號"
                        : "已同步取消網易雲帳號的歌單收藏"
                } catch {
                    statusMessage = "本地收藏已更新，但同步到網易雲失敗：\(error.localizedDescription)"
                }
            }
        case SourceRegistry.spotifyId:
            guard spotify.isConnected else {
                statusMessage = nowFavorite
                    ? "已收藏歌單（本機）；連結 Spotify 後可同步到 Spotify 帳號"
                    : "已取消收藏歌單（本機）；尚未連結 Spotify，未同步取消"
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await spotify.setPlaylistFollowed(id: favorite.playlistId,
                                                          followed: nowFavorite)
                    statusMessage = nowFavorite
                        ? "已同步收藏到 Spotify 帳號"
                        : "已同步取消 Spotify 帳號的歌單收藏"
                } catch {
                    statusMessage = spotifySyncFailureMessage(
                        action: nowFavorite ? "同步收藏歌單到 Spotify" : "同步取消 Spotify 歌單收藏",
                        error: error)
                }
            }
        default:
            statusMessage = nowFavorite
                ? "已收藏歌單（本機）；此來源不支援帳號同步"
                : "已取消收藏歌單（本機）"
        }
    }

    // MARK: - 本地自建歌單（我的歌單）
    //
    // UserDefaults JSON 持久化（key: local_playlists），做法同 likedTracks。
    // 曲目以 Track 儲存且不存串流 URL，播放時重新解析；Spotify 曲目
    // 播放時逐首換源（同我喜歡），一起聽房間內同步換源後佇列。
    // 換源播放中的曲目加入歌單時以原曲（Spotify）為準，同愛心收藏。
    // 歌單增刪改名屬個人行為，不送一起聽同步訊息。

    private func persistLocalPlaylists() {
        if let data = try? JSONEncoder().encode(localPlaylists) {
            UserDefaults.standard.set(data, forKey: "local_playlists")
        }
    }

    private func sanitizedForLocalPlaylist(_ track: Track) -> Track {
        var saved = originTrack(for: track)
        saved.streamUrl = nil
        saved.streamUrls = nil
        return saved
    }

    /// 新建歌單；name 為空時自動命名。可同時把一首歌加入新歌單。
    @discardableResult
    func createLocalPlaylist(name: String, adding track: Track? = nil) -> LocalPlaylist {
        var trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            trimmed = "我的歌單"
            var suffix = 2
            while localPlaylists.contains(where: { $0.name == trimmed }) {
                trimmed = "我的歌單 \(suffix)"
                suffix += 1
            }
        }
        var playlist = LocalPlaylist(name: trimmed)
        if let track {
            playlist.tracks = [sanitizedForLocalPlaylist(track)]
        }
        localPlaylists.insert(playlist, at: 0)
        persistLocalPlaylists()
        statusMessage = track == nil
            ? "已新建歌單「\(trimmed)」"
            : "已新建歌單「\(trimmed)」並加入歌曲"
        return playlist
    }

    func renameLocalPlaylist(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = localPlaylists.firstIndex(where: { $0.id == id }) else {
            if trimmed.isEmpty { statusMessage = "歌單名稱不能為空" }
            return
        }
        localPlaylists[idx].name = trimmed
        localPlaylists[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        persistLocalPlaylists()
        statusMessage = "已改名為「\(trimmed)」"
    }

    func deleteLocalPlaylist(id: String) {
        guard let idx = localPlaylists.firstIndex(where: { $0.id == id }) else { return }
        let name = localPlaylists[idx].name
        localPlaylists.remove(at: idx)
        persistLocalPlaylists()
        statusMessage = "已刪除歌單「\(name)」"
    }

    func isInLocalPlaylist(_ track: Track, playlistId: String) -> Bool {
        guard let playlist = localPlaylists.first(where: { $0.id == playlistId }) else {
            return false
        }
        let key = favoriteKey(originTrack(for: track))
        return playlist.tracks.contains { favoriteKey($0) == key }
    }

    func isCurrentTrackInLocalPlaylist(_ playlistId: String) -> Bool {
        guard let track = currentTrack else { return false }
        return isInLocalPlaylist(track, playlistId: playlistId)
    }

    /// 把歌曲加入本地歌單（已存在則不重複加入）。
    @discardableResult
    func addToLocalPlaylist(_ track: Track, playlistId: String) -> Bool {
        guard let idx = localPlaylists.firstIndex(where: { $0.id == playlistId }) else {
            return false
        }
        let saved = sanitizedForLocalPlaylist(track)
        if localPlaylists[idx].tracks.contains(where: { favoriteKey($0) == favoriteKey(saved) }) {
            statusMessage = "「\(saved.name)」已在歌單「\(localPlaylists[idx].name)」中"
            return false
        }
        localPlaylists[idx].tracks.append(saved)
        localPlaylists[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        persistLocalPlaylists()
        statusMessage = "已加入歌單「\(localPlaylists[idx].name)」"
        return true
    }

    @discardableResult
    func addCurrentTrackToLocalPlaylist(playlistId: String) -> Bool {
        guard let track = currentTrack else { return false }
        return addToLocalPlaylist(track, playlistId: playlistId)
    }

    func removeFromLocalPlaylist(_ track: Track, playlistId: String) {
        guard let idx = localPlaylists.firstIndex(where: { $0.id == playlistId }) else {
            return
        }
        let key = favoriteKey(originTrack(for: track))
        localPlaylists[idx].tracks.removeAll { favoriteKey($0) == key }
        localPlaylists[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        persistLocalPlaylists()
        statusMessage = "已從歌單移除"
    }

    func removeLocalPlaylistTracks(playlistId: String, at offsets: IndexSet) {
        guard let idx = localPlaylists.firstIndex(where: { $0.id == playlistId }) else {
            return
        }
        for offset in offsets.sorted(by: >) where offset < localPlaylists[idx].tracks.count {
            localPlaylists[idx].tracks.remove(at: offset)
        }
        localPlaylists[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        persistLocalPlaylists()
    }

    func moveLocalPlaylistTracks(playlistId: String, from offsets: IndexSet, to destination: Int) {
        guard let idx = localPlaylists.firstIndex(where: { $0.id == playlistId }) else {
            return
        }
        var tracks = localPlaylists[idx].tracks
        let moving = offsets.sorted().compactMap { $0 < tracks.count ? tracks[$0] : nil }
        for offset in offsets.sorted(by: >) where offset < tracks.count {
            tracks.remove(at: offset)
        }
        let insertAt = min(max(0, destination - offsets.filter { $0 < destination }.count),
                           tracks.count)
        tracks.insert(contentsOf: moving, at: insertAt)
        localPlaylists[idx].tracks = tracks
        localPlaylists[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        persistLocalPlaylists()
    }

    /// 播放本地歌單（播放全部或從指定曲目開始）。
    func playLocalPlaylist(id: String, startAt index: Int = 0) async {
        guard let playlist = localPlaylists.first(where: { $0.id == id }),
              !playlist.tracks.isEmpty else {
            statusMessage = "歌單是空的，先加入歌曲吧"
            return
        }
        await playTrackList(playlist.tracks, startAt: index,
                            failureMessage: "歌單暫時無法播放（換源失敗）")
    }

    // MARK: - Room hosting / joining
    /// 建立房間；成功返回 nil，失敗返回錯誤文案
    func createRoom(server: String?) async -> String? {
        guard let track = currentTrack, !queue.isEmpty else {
            return "請先在「發現」或「搜尋」播放一首歌，再建立一起聽房間"
        }
        if track.channelId == SourceRegistry.spotifyId {
            return "Spotify 歌曲請先用「換源播放」在本 App 內播放，再建立一起聽房間（成員才能一起聽）"
        }
        if track.channelId == SourceRegistry.subsonicId {
            return "Subsonic 自建伺服器歌曲只能在本機播放，無法用它建立一起聽房間（成員沒有你的伺服器憑證）"
        }
        let snapshot = InitialSnapshot(
            queue: queue,
            currentIndex: currentIndex,
            track: track,
            settings: RoomSettings(),
            isPlaying: isPlaying,
            positionMs: positionMs,
            repeatMode: repeatMode,
            shuffleEnabled: shuffleEnabled,
            shuffleRestoreQueue: nil
        )
        do {
            let link = try await ltw.createRoom(server: server, snapshot: snapshot)
            isController = ltw.isController
            resetPlaybackRateForRoom()
            if let state = ltw.roomState {
                applyRoomState(state)
            }
            UIPasteboard.general.string = link
            statusMessage = "房間已建立：\(ltw.roomId ?? "")"
            return nil
        } catch {
            let msg = error.localizedDescription
            statusMessage = "建立失敗：\(msg)"
            return msg
        }
    }

    /// 加入房間；成功返回 nil，失敗返回錯誤文案
    func joinRoom(server: String?, invite: String) async -> String? {
        do {
            try await ltw.joinRoom(server: server, invite: invite)
            isController = ltw.isController
            resetPlaybackRateForRoom()
            if let state = ltw.roomState {
                applyRemoteState(state, expectedPositionMs: nil,
                                 receivedAtMs: LTWClient.nowMs(), causedByMe: false)
            }
            statusMessage = "已加入房間 \(ltw.roomId ?? "")"
            return nil
        } catch {
            let msg = error.localizedDescription
            statusMessage = "加入失敗：\(msg)"
            return msg
        }
    }

    func leaveRoom() {
        beginPlayIntent()
        startTask = nil
        clearSleepLocalPause()
        // 同步清除本地房間身分，UI 立刻回到未入房（可馬上加入新房間）；
        // 通知伺服器在背景完成，不讓網路延遲卡住離開動作。
        if let detached = ltw.detachRoomForLeave() {
            Task { await ltw.notifyLeave(detached) }
        }
        isController = false
        restorePlaybackRatePreference()
        statusMessage = "已離開房間"
    }

    /// App 回到前景時驗證一起聽房間身分，避免幽靈房間擋住加入新房。
    func validateRoomPresence() {
        guard ltw.isInRoom else { return }
        Task { await ltw.validatePresenceOnForeground() }
    }

    // MARK: - LTW event handling
    private func handleLTWEvent(_ event: LTWEvent) {
        let receivedAt = LTWClient.nowMs()
        switch event {
        case .welcome(let role, let state, let expected, _):
            isController = (role == "controller")
            if let state {
                applyRemoteState(state, expectedPositionMs: expected,
                                 receivedAtMs: receivedAt, causedByMe: false)
            }

        case .stateUpdated(let state, let expected, _, let causedBy):
            let causedByMe = (causedBy?["userUuid"] as? String) == ltw.activeUserUuid
            if let state {
                applyRemoteState(state, expectedPositionMs: expected,
                                 receivedAtMs: receivedAt, causedByMe: causedByMe)
            }

        case .roomSuspended:
            statusMessage = "房主暫時離線，房間已掛起"

        case .roomResumed:
            statusMessage = "房主已恢復，繼續播放"

        case .roomClosed(let reason):
            isController = false
            clearSleepLocalPause()
            engine.pause()
            isPlaying = false
            restorePlaybackRatePreference()
            refreshNowPlaying()
            if let reason, !reason.isEmpty {
                statusMessage = "房間已關閉：\(reason)"
            } else {
                statusMessage = "房間已關閉"
            }
            Task { await ltw.leave() }

        case .roomStaleCleared(let reason):
            // 舊房間殘留狀態已清除：退出房間身分但不暫停本機播放，
            // 使用者可直接建立/加入新房間。
            isController = false
            clearSleepLocalPause()
            restorePlaybackRatePreference()
            statusMessage = reason.map { "\($0)，已退出舊房間，可加入新房間" }
                ?? "已退出舊房間，可加入新房間"

        case .controlResult(let ok, let message, _):
            if !ok {
                if let message, !message.isEmpty {
                    statusMessage = "操作被拒絕：\(message)"
                } else {
                    statusMessage = "操作被伺服器拒絕"
                }
            }

        case .error(let msg):
            statusMessage = "房間錯誤：\(msg)"

        case .pong:
            break
        }
    }

    /// 只同步房間元資訊（佇列/序號/播放模式）
    private func applyRoomState(_ state: RoomState) {
        if let q = state.queue, !q.isEmpty { queue = q }
        if let idx = state.currentIndex, !queue.isEmpty {
            currentIndex = min(max(0, idx), queue.count - 1)
        }
        if let p = state.playback {
            if let r = p.repeatMode { repeatMode = r }
            if let s = p.shuffleEnabled { shuffleEnabled = s }
        }
    }

    /// 應用遠端房間狀態到本地播放器
    private func applyRemoteState(_ state: RoomState, expectedPositionMs: Int64?,
                                  receivedAtMs: Int64, causedByMe: Bool) {
        if causedByMe { return }
        if playbackRate != 1.0 { playbackRate = 1.0 }
        applyRoomState(state)
        guard let track = currentTrack else { return }
        let shouldPlay = (state.playback?.state ?? "paused") == "playing"

        let now = LTWClient.nowMs()
        let target: Int64
        if let exp = expectedPositionMs {
            let elapsed = max(0, now - receivedAtMs)
            target = max(0, exp + (shouldPlay ? elapsed : 0))
        } else {
            let serverNow = now + ltw.serverTimeOffsetMs
            target = state.estimatedPositionMs(serverNowMs: serverNow)
        }

        if sleepLocalPauseActive {
            // 睡眠定時只停本機：記錄房間最新進度供手動續播對齊，
            // 不喚醒本機、也不送任何同步訊息。
            sleepSuppressedRemotePositionMs = target
            sleepSuppressedRemoteAt = Date()
            sleepSuppressedRemotePlaying = shouldPlay
            sleepPausedPositionMs = target
            sleepPausedAt = Date()
            engine.pause()
            isPlaying = false
            refreshNowPlaying()
            return
        }

        let sameTrack = engine.currentTrack?.stableKey == track.stableKey
            && engine.currentTrack?.audioId == track.audioId
        if !sameTrack {
            // 房間切歌是新的播放意圖：作廢本機未完成的舊換源/解析，
            // 避免舊音訊晚到蓋掉房間當前曲目。
            let generation = beginPlayIntent()
            let received = receivedAtMs
            startTask = Task { [weak self] in
                guard let self else { return }
                let extra = shouldPlay ? max(0, LTWClient.nowMs() - received) : 0
                await self.startLocal(track: track, startAtMs: target + extra,
                                      shouldPlay: shouldPlay, generation: generation)
            }
            return
        }

        if shouldPlay != isPlaying {
            if shouldPlay { engine.play(); isPlaying = true } else { engine.pause(); isPlaying = false }
            applyPlaybackRateToEngine()
        }
        let drift = abs(positionMs - target)
        let threshold: Int64 = shouldPlay ? 900 : 400
        if drift > threshold {
            positionMs = target
            engine.seek(to: Double(target) / 1000.0)
        }
        activeLyricIndex = LyricParser.activeIndex(for: positionMs, in: lyrics)
        refreshNowPlaying()
    }

    // MARK: - Track ended
    private func handleTrackEnded() {
        guard let finished = currentTrack else { return }
        // 睡眠定時「播完本首停止」優先於單曲迴圈與自動切歌：
        // 只停本機，不送 trackFinished、不推進房間。
        if sleepAfterCurrentTrack {
            sleepAfterCurrentTrack = false
            activateSleepLocalPause(endOfTrack: true)
            return
        }
        // 聽眾播完不自行切歌，等房主推進（下一次狀態同步會切歌）
        if ltw.isInRoom && !isController {
            isPlaying = false
            engine.pause()
            return
        }
        if repeatMode == 1 {
            engine.seek(to: 0)
            engine.play()
            isPlaying = true
            positionMs = 0
            applyPlaybackRateToEngine()
            refreshNowPlaying()
            if ltw.isInRoom {
                ltw.sendPlay(positionMs: 0, track: finished, queue: queue, currentIndex: currentIndex,
                             repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
            }
            return
        }
        guard !queue.isEmpty else { return }
        // 順序模式播到最後一首且非列表迴圈時停住，不繞回第一首假裝隨機；
        // 隨機模式才跳隨機首（nextQueueIndex）。
        if !shuffleEnabled, repeatMode != 2, currentIndex >= queue.count - 1 {
            isPlaying = false
            engine.pause()
            refreshNowPlaying()
            return
        }
        let generation = beginPlayIntent()
        currentIndex = nextQueueIndex()
        guard let nextTrack = currentTrack else { return }
        startTask = Task { [weak self] in
            guard let self else { return }
            await self.startLocal(track: nextTrack, startAtMs: 0, shouldPlay: true,
                                  generation: generation)
            if self.isCurrentGeneration(generation), self.ltw.isInRoom {
                let isCtrl = self.isController
                self.ltw.sendTrackFinished(
                    finishedStableKey: finished.stableKey,
                    track: isCtrl ? self.currentTrack : nil,
                    queue: isCtrl ? self.queue : [],
                    currentIndex: self.currentIndex,
                    shouldPlay: true,
                    repeatMode: self.repeatMode,
                    shuffleEnabled: self.shuffleEnabled
                )
            }
        }
    }

    // MARK: - Stream resolution (按音源路由 / 多源備援，對齊原版 NeteasePlaybackUrls)
    private func trackKey(_ track: Track) -> String {
        "\(track.channelId):\(track.audioId)"
    }

    private func sharedStreamURL(for track: Track) -> String? {
        if let u = track.streamUrl, !u.isEmpty { return u }
        if let u = track.streamUrls?.first(where: { !$0.isEmpty }) { return u }
        return nil
    }

    /// 解析某首歌的可播放地址：
    /// - 本地 / B 站曲目直接解析各自平臺；
    /// - 網易雲走「音質級聯 → 本地匹配 → B 站自動換源 → 試聽片段備援 → 失敗分類」，
    ///   瞬時失敗按原版退避（250ms × n，最多 5 次；未確認失敗 1 次；明確無版權不重試）。
    private func resolveStream(for track: Track,
                               allowAlternate: Bool = true,
                               failedBiliCandidate: String? = nil,
                               deferAlternates: Bool = false,
                               allowDownloadedFile: Bool = true) async -> StreamResolveResult {
        // 離線下載優先：已下載的歌直接播本機檔案（無網路也能播）。
        // 播放失敗重新整理 / 下載解析時傳 allowDownloadedFile: false 改走線上音源，
        // 避免損壞的下載檔反覆重試同一檔案。
        if allowDownloadedFile, track.channelId != SourceRegistry.localId,
           let fileURL = DownloadManager.shared.localFileURL(for: track) {
            let downloaded = DownloadManager.shared.downloadedTrack(for: track)
            return .success(ResolvedAudio(url: fileURL.absoluteString,
                                          sourceLabel: "離線下載",
                                          qualityLabel: downloaded?.qualityLabel ?? "離線下載檔案",
                                          isLocalFile: true))
        }
        if track.channelId == SourceRegistry.localId {
            guard let uri = track.mediaUri, !uri.isEmpty else {
                return .failure(StreamResolveFailure(kind: .definitive,
                                                     message: "本地檔案不可用（請重新從「檔案」匯入）"))
            }
            return .success(ResolvedAudio(url: uri, qualityLabel: "本地檔案 · 原始音質"))
        }

        if track.channelId == SourceRegistry.bilibiliId {
            do {
                let resolved = try await bilibili.resolveStreams(bvid: track.audioId, cid: track.subAudioId)
                guard let url = resolved.urls.first, !url.isEmpty else {
                    return .failure(StreamResolveFailure(kind: .unconfirmed, message: "B站未返回可播放的音訊流"))
                }
                var audio = ResolvedAudio(url: url, qualityLabel: resolved.qualityLabel,
                                          biliCid: resolved.cid)
                audio.alternates = resolved.urls.dropFirst().map {
                    ResolvedAudio(url: $0, qualityLabel: resolved.qualityLabel,
                                  biliCid: resolved.cid)
                }
                return .success(audio)
            } catch {
                return .failure(StreamResolveFailure(kind: .transient,
                                                     message: "B站解析失敗：\(error.localizedDescription)"))
            }
        }

        if track.channelId == SourceRegistry.youtubeMusicId {
            var lastFailure: StreamResolveFailure?
            for attempt in 0..<2 {
                if Task.isCancelled {
                    return .failure(StreamResolveFailure(kind: .cancelled, message: "已取消"))
                }
                do {
                    let resolved = try await youtube.resolveAudio(videoId: track.audioId)
                    let codec = resolved.mime.contains("mp4") ? "AAC" : resolved.mime
                    let label = resolved.bitrateKbps > 0
                        ? "YouTube \(codec) · \(resolved.bitrateKbps)kbps" : "YouTube 音源"
                    return .success(ResolvedAudio(url: resolved.url, qualityLabel: label))
                } catch is CancellationError {
                    return .failure(StreamResolveFailure(kind: .cancelled, message: "已取消"))
                } catch let error as YouTubeError {
                    if case .loginRequired = error {
                        return .failure(StreamResolveFailure(kind: .requiresLogin,
                                                             message: error.localizedDescription))
                    }
                    lastFailure = StreamResolveFailure(kind: .unconfirmed, message: error.localizedDescription)
                } catch {
                    lastFailure = StreamResolveFailure(kind: .transient,
                                                       message: "YouTube 解析失敗：\(error.localizedDescription)")
                }
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            return .failure(lastFailure ?? StreamResolveFailure(kind: .unconfirmed,
                                                                message: "YouTube 未返回可播放音訊流"))
        }

        if track.channelId == SourceRegistry.subsonicId {
            // Subsonic：播放當下才產生帶 token auth 的 stream URL，
            // Track 本身不存 URL（佇列/歌單/同步/一起聽都不外洩憑證）。
            guard SubsonicAPI.shared.isConfigured else {
                return .failure(StreamResolveFailure(
                    kind: .definitive,
                    message: "尚未設定 Subsonic 伺服器（設定頁「Subsonic 自建伺服器」填 URL / 帳號 / 密碼）"))
            }
            guard let url = SubsonicAPI.shared.streamURL(songId: track.audioId) else {
                return .failure(StreamResolveFailure(
                    kind: .definitive,
                    message: "Subsonic 伺服器設定無效，請到設定頁檢查"))
            }
            // 預設不轉碼：直接串流伺服器原始檔案（不壓縮）；
            // 使用者在設定開啟強制 MP3 時才降為 320kbps。
            let label = SubsonicAPI.shared.forceTranscodeMP3
                ? "Subsonic MP3 · 320kbps（強制轉碼）" : "Subsonic 原始檔案 · 不轉碼"
            return .success(ResolvedAudio(url: url.absoluteString, qualityLabel: label))
        }

        if track.channelId == SourceRegistry.spotifyId {
            // Spotify 官方不允許第三方 App 串流完整歌曲：本機只能播 30 秒試聽
            // （preview_url 已大規模下線，多半不存在）。完整播放請用 Web API
            // Player 控制 Spotify，或換源到網易雲/B站（一起聽一律走換源）。
            if let preview = sharedStreamURL(for: track), !preview.isEmpty {
                return .success(ResolvedAudio(url: preview, notice: "Spotify 30 秒試聽", qualityLabel: "Spotify 試聽片段", isPreview: true))
            }
            return .failure(StreamResolveFailure(
                kind: .definitive,
                message: "Spotify 歌曲無法在本 App 內直接串流完整版，請用「在 Spotify 播放」或「換源播放」"))
        }

        var retryNumber = 0
        while true {
            if Task.isCancelled {
                return .failure(StreamResolveFailure(kind: .cancelled, message: "已取消"))
            }
            let result = await resolveNeteaseOnce(for: track,
                                                  allowAlternate: allowAlternate,
                                                  failedBiliCandidate: failedBiliCandidate,
                                                  deferAlternates: deferAlternates)
            guard case .failure(let failure) = result else { return result }
            let allowed: Int
            switch failure.kind {
            case .transient: allowed = AutoSourceSwitch.transientRetryCount
            case .unconfirmed: allowed = 1
            case .definitive, .requiresLogin, .cancelled: allowed = 0
            }
            if retryNumber >= allowed { return result }
            retryNumber += 1
            try? await Task.sleep(nanoseconds: UInt64(250 * retryNumber) * 1_000_000)
        }
    }

    /// 單次請求某個音質（供首選音質與併發降級複用）。
    private func fetchNeteaseLevel(track: Track, level: String) async -> NeteaseSingleOutcome {
        do {
            let attempt = try await netease.fetchPlayback(id: track.audioId, level: level)
            switch attempt {
            case .requiresLogin:
                return .requiresLogin
            case .success(let stream):
                var url = stream.url
                if url.hasPrefix("http://") {
                    url = "https://" + url.dropFirst("http://".count)
                }
                // 實際回傳檔位低於請求檔位 = 被降級（會員/地區/未登入），
                // 明確標示原因，不讓使用者以為在聽無損其實是壓縮版。
                var downgradeReason: String?
                if let actual = StreamQuality.fromApiLevel(stream.level),
                   let requested = StreamQuality.fromApiLevel(level),
                   actual.rank < requested.rank {
                    downgradeReason = netease.isLoggedIn
                        ? "已降級至帳號可用最高音質（會員/地區限制）"
                        : "已降級：未登入網易雲"
                }
                let audio = ResolvedAudio(url: url,
                                          notice: stream.isPreview ? "僅可試聽片段" : nil,
                                          qualityLabel: stream.qualityLabel,
                                          qualityDowngradeReason: downgradeReason,
                                          isPreview: stream.isPreview)
                return stream.isPreview ? .preview(audio) : .full(audio)
            case .failure(let reason, let requiresPurchase):
                return .failure(reason, requiresPurchase)
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .transient("網易雲解析異常：\(error.localizedDescription)")
        }
    }

    /// 單輪網易雲解析（提速版）：
    /// 1) 先只請求使用者所選音質——網易雲介面通常會自動降級返回當前帳號可用的最高音質，
    ///    不再像原版那樣對 8 檔音質逐個序列等待（無版權歌曲可省 7 次請求 ≈ 0.4~0.8s）；
    /// 2) 首選音質明確不可播（無版權 / 無地址）時，其餘音質**併發**降級，按優先順序取結果；
    /// 3) 需要登入 / 僅試聽片段時立刻停止，轉本地曲庫 / B 站自動換源尋找完整版。
    private func resolveNeteaseOnce(for track: Track,
                                    allowAlternate: Bool,
                                    failedBiliCandidate: String?,
                                    deferAlternates: Bool) async -> StreamResolveResult {
        let candidates = NeteaseAPI.qualityCandidates(preferred: netease.quality.apiLevel)
        var previewFallback: ResolvedAudio?
        var requiresLogin = false
        var lastFailure: NeteasePlaybackFailureReason?
        var lastRequiresPurchase = false

        if let firstLevel = candidates.first {
            let firstOutcome = await fetchNeteaseLevel(track: track, level: firstLevel)
            switch firstOutcome {
            case .full(let audio):
                return .success(audio)
            case .preview(let audio):
                previewFallback = audio
            case .requiresLogin:
                requiresLogin = true
            case .failure(let reason, let purchase):
                lastFailure = reason
                lastRequiresPurchase = purchase
            case .transient(let message):
                return .failure(StreamResolveFailure(kind: .transient, message: message))
            case .cancelled:
                return .failure(StreamResolveFailure(kind: .cancelled, message: "已取消"))
            }
        }

        if !requiresLogin, previewFallback == nil, lastFailure != nil, candidates.count > 1 {
            let rest = Array(candidates.dropFirst())
            let outcomes = await withTaskGroup(of: (Int, NeteaseSingleOutcome).self) { group in
                for (idx, level) in rest.enumerated() {
                    group.addTask { [weak self] in
                        guard let self else { return (idx, NeteaseSingleOutcome.cancelled) }
                        return (idx, await self.fetchNeteaseLevel(track: track, level: level))
                    }
                }
                var collected: [(Int, NeteaseSingleOutcome)] = []
                for await item in group { collected.append(item) }
                return collected.sorted { $0.0 < $1.0 }
            }
            var fallbackFull: ResolvedAudio?
            for (_, outcome) in outcomes {
                switch outcome {
                case .full(let audio):
                    if fallbackFull == nil { fallbackFull = audio }
                case .preview(let audio):
                    if previewFallback == nil { previewFallback = audio }
                case .requiresLogin:
                    requiresLogin = true
                case .failure(let reason, let purchase):
                    lastFailure = reason
                    lastRequiresPurchase = purchase
                case .transient:
                    break
                case .cancelled:
                    return .failure(StreamResolveFailure(kind: .cancelled, message: "已取消"))
                }
                if fallbackFull != nil { break }
            }
            if let audio = fallbackFull { return .success(audio) }
        }

        var searchedAutoBili = false
        // 版權/地區限制在臺灣常見回傳是「空 url」而非明確無版權碼，
        // 會被分類為 .noPlayUrl；舊條件只在試聽片段 / .noPermission 時換源，
        // 空 url 直接跳過換源、整首播不了。空 url 與需要登入也一併觸發換源。
        if allowAlternate, previewFallback != nil || lastFailure == .noPermission
            || lastFailure == .noPlayUrl || requiresLogin {
            if let alternate = await resolveAlternateSource(for: track,
                                                            failedBiliCandidate: failedBiliCandidate,
                                                            deferAlternates: deferAlternates) {
                return .success(alternate)
            }
            searchedAutoBili = autoBiliSourceEnabled
        }

        if let preview = previewFallback { return .success(preview) }
        if requiresLogin {
            return .failure(StreamResolveFailure(kind: .requiresLogin,
                                                 message: "網易雲該歌曲需要登入（或會員）後播放，已嘗試換源但未找到可替代音源"))
        }

        var kind: StreamResolveFailure.Kind
        if lastFailure == .noPermission {
            kind = .definitive
        } else if lastFailure == .noPlayUrl {
            kind = .unconfirmed
        } else {
            kind = .transient
        }
        if kind == .definitive && searchedAutoBili { kind = .unconfirmed }

        let message: String
        if lastFailure == .noPermission {
            message = lastRequiresPurchase
                ? "網易雲需要會員或購買，未找到可替代音源"
                : "網易雲無版權或已下架，未找到可替代音源"
        } else if lastFailure == .noPlayUrl {
            message = "網易雲未返回播放地址，未找到可替代音源"
        } else {
            message = "網易雲解析失敗（檢查登入或網路）"
        }
        return .failure(StreamResolveFailure(kind: kind, message: message))
    }

    /// 原版 resolveNeteaseAlternateSource：先本地曲庫匹配，再（聽眾）複用房間共享音訊連結，最後 B 站自動換源。
    private func resolveAlternateSource(for track: Track,
                                        failedBiliCandidate: String?,
                                        deferAlternates: Bool) async -> ResolvedAudio? {
        if autoLocalSourceEnabled {
            let candidates = AutoSourceSwitch.selectLocalFallbackCandidates(track: track, localTracks: local.tracks)
            for candidate in candidates {
                if let uri = candidate.mediaUri, !uri.isEmpty {
                    return ResolvedAudio(url: uri, sourceLabel: "本地音源", qualityLabel: "本地檔案 · 原始音質")
                }
            }
        }
        if ltw.isInRoom && !isController, let shared = sharedStreamURL(for: track) {
            return ResolvedAudio(url: shared, sourceLabel: "共享音源", qualityLabel: "房間共享音源")
        }
        if autoBiliSourceEnabled {
            return await resolveAutoBiliSource(for: track,
                                               failedBiliCandidate: failedBiliCandidate,
                                               deferAlternates: deferAlternates)
        }
        return nil
    }

    /// B 站自動換源（原版 NeteaseFallbackResolver + selectNeteaseBiliSources 的併發提速版）：
    /// - 上次命中的候選優先直接複用（15 分鐘內已解析音訊流瞬時返回）；
    /// - 3 組查詢（歌名 歌手 / 歌手 歌名 / 歌名，各加「無損」）**併發**搜尋，合併去重後按候選得分降序；
    /// - 候選最多 3 路**併發**解析（明文 pagelist 快路徑 → 選分 P → playurl），任一候選成功立即採用並取消其餘；
    /// - 失敗候選排除後重搜（播放中斷重新整理 / 換源失敗重試路徑）。
    private func resolveAutoBiliSource(for track: Track,
                                       failedBiliCandidate: String?,
                                       deferAlternates: Bool) async -> ResolvedAudio? {
        let key = trackKey(track)
        var visited = Set<String>()
        if let failed = failedBiliCandidate, !failed.isEmpty { visited.insert(failed) }

        // 0. 上次命中的候選：優先複用未過期的音訊地址快取
        if let cached = autoBiliCache[key], !visited.contains(cached.bvid) {
            visited.insert(cached.bvid)
            if let hit = cachedAutoBiliAudio(key: key, bvid: cached.bvid) {
                return hit
            }
            if let resolved = await resolveBiliCandidate(track: track, bvid: cached.bvid) {
                return resolved
            }
        }

        var queries = AutoSourceSwitch.buildQueries(for: track)
        guard !queries.isEmpty else { return nil }
        // 舊版每組查詢都加「無損」，官方 MV / 一般原曲上傳被排序擠出
        // 第一頁而找不到；現在以原查詢（含簡體/別名變體）為主，
        // 只多加一組無損查詢找高音質上傳。
        queries.append("\(queries[0]) 無損")
        statusMessage = "網易雲無完整音源，正在自動匹配 B 站音源…"
        let durationFilter = AutoSourceSwitch.durationFilter(durationMs: track.durationMs)

        // 1. 多組查詢併發搜尋
        var rankedAll: [BiliVideo] = []
        var seenBvid = Set<String>()
        await withTaskGroup(of: (Int, [BiliVideo]).self) { group in
            for (idx, query) in queries.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (idx, []) }
                    let list = await self.rankedBiliCandidates(query: query,
                                                               track: track,
                                                               durationFilter: durationFilter)
                    return (idx, list)
                }
            }
            var byOrder: [(Int, [BiliVideo])] = []
            for await item in group { byOrder.append(item) }
            byOrder.sort { $0.0 < $1.0 }
            for (_, list) in byOrder {
                for video in list where seenBvid.insert(video.bvid).inserted {
                    rankedAll.append(video)
                }
            }
        }

        guard !rankedAll.isEmpty else { return nil }
        rankedAll.sort { a, b in
            let scoreA = AutoSourceSwitch.score(track: track, title: a.name, author: a.author,
                                                durationSec: a.durationSeconds ?? 0,
                                                extraText: "\(a.description ?? "") \(a.tags ?? "")")
            let scoreB = AutoSourceSwitch.score(track: track, title: b.name, author: b.author,
                                                durationSec: b.durationSeconds ?? 0,
                                                extraText: "\(b.description ?? "") \(b.tags ?? "")")
            if scoreA != scoreB { return scoreA > scoreB }
            return (a.playCount ?? 0) > (b.playCount ?? 0)
        }
        let pending = rankedAll.filter { !visited.contains($0.bvid) }
        guard !pending.isEmpty else { return nil }
        for item in pending { visited.insert(item.bvid) }

        // 2. 併發解析候選（最多 3 路），第一個成功即返回
        var primary: ResolvedAudio?
        await withTaskGroup(of: ResolvedAudio?.self) { group in
            var nextIndex = 0
            var active = 0
            let maxConcurrent = 3
            while active < maxConcurrent && nextIndex < pending.count {
                let cand = pending[nextIndex]
                nextIndex += 1
                active += 1
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    return await self.resolveBiliCandidate(track: track, bvid: cand.bvid,
                                                           searchCandidate: cand)
                }
            }
            while active > 0 {
                guard let result = await group.next() else { break }
                active -= 1
                if let resolved = result {
                    primary = resolved
                    group.cancelAll()
                    break
                }
                if nextIndex < pending.count {
                    let cand = pending[nextIndex]
                    nextIndex += 1
                    active += 1
                    group.addTask { [weak self] in
                        guard let self else { return nil }
                        return await self.resolveBiliCandidate(track: track, bvid: cand.bvid,
                                                               searchCandidate: cand)
                    }
                }
            }
        }
        _ = deferAlternates
        return primary
    }

    private func rankedBiliCandidates(query: String, track: Track, durationFilter: Int) async -> [BiliVideo] {
        let cacheKey = "\(query)|\(durationFilter)"
        if let entry = biliSearchCache[cacheKey], Date().timeIntervalSince(entry.at) < 60 {
            return AutoSourceSwitch.rankCandidates(entry.items, for: track)
        }
        var items: [BiliVideo] = []
        do {
            // pageSize 50（實測 API 接受）：冷門歌原曲常排在 20 名之後，
            // 只看第一頁 20 筆會被翻唱/鋼琴版擠掉。
            items = try await bilibili.search(keyword: query, page: 1, pageSize: 50, duration: durationFilter)
        } catch is CancellationError {
            return []
        } catch {
            items = []
        }
        var ranked = AutoSourceSwitch.rankCandidates(items, for: track)
        if ranked.isEmpty && durationFilter != 0 {
            // 時長篩選把候選全擋掉時（官方 MV 較長）改用不限時長重搜；
            // 舊版只在結果全空時才重搜，全部被拒絕就直接放棄。
            let retry = (try? await bilibili.search(keyword: query, page: 1, pageSize: 50, duration: 0)) ?? []
            if !retry.isEmpty {
                items = retry
                ranked = AutoSourceSwitch.rankCandidates(items, for: track)
            }
        }
        if !items.isEmpty {
            if biliSearchCache.count > 60 { biliSearchCache.removeAll() }
            biliSearchCache[cacheKey] = (items: items, at: Date())
        }
        return ranked
    }

    private func cachedAutoBiliAudio(key: String, bvid: String) -> ResolvedAudio? {
        let cacheKey = "\(key):\(bvid)"
        guard let entry = autoBiliAudioCache[cacheKey],
              Date().timeIntervalSince(entry.at) < 900 else {
            autoBiliAudioCache[cacheKey] = nil
            return nil
        }
        return entry.audio
    }

    /// 解析單個 B 站候選：
    /// 快路徑：明文 `/x/player/pagelist`（~0.09s，無需 wbi 簽名）替代 `wbi/view`（~0.16s + 簽名），
    /// 標題/UP 主直接複用搜尋結果；分 P 評分（≥70）→ 解析音訊流 → 寫入候選與音訊快取。
    private func resolveBiliCandidate(track: Track, bvid: String,
                                      searchCandidate: BiliVideo? = nil) async -> ResolvedAudio? {
        if Task.isCancelled { return nil }
        let key = trackKey(track)
        if let hit = cachedAutoBiliAudio(key: key, bvid: bvid) { return hit }
        do {
            var infoTitle = ""
            var ownerName = ""
            var pages: [BilibiliAPI.VideoPageInfo] = []
            var usedFastPath = false
            if let cand = searchCandidate {
                let fastPages = (try? await bilibili.pagelist(bvid: bvid)) ?? []
                if !fastPages.isEmpty {
                    infoTitle = cand.name
                    ownerName = cand.author
                    pages = fastPages
                    usedFastPath = true
                }
            }
            if !usedFastPath {
                let info = try await bilibili.videoPages(bvid: bvid)
                infoTitle = info.title
                ownerName = info.ownerName
                pages = info.pages
            }
            if Task.isCancelled { return nil }
            let candidate = searchCandidate ?? BiliVideo(bvid: bvid, name: infoTitle, author: ownerName,
                                                         coverUrl: nil,
                                                         durationSeconds: pages.first?.durationSec)
            guard !pages.isEmpty,
                  let match = AutoSourceSwitch.selectPage(track: track, candidate: candidate,
                                                          videoTitle: infoTitle, ownerName: ownerName,
                                                          pages: pages),
                  match.score >= AutoSourceSwitch.minAcceptScore else { return nil }
            let resolved = try await bilibili.resolveStreams(bvid: bvid, cid: match.page.cid)
            if Task.isCancelled { return nil }
            guard let url = resolved.urls.first, !url.isEmpty else { return nil }
            autoBiliCache[key] = (bvid: bvid, cid: match.page.cid, title: infoTitle)
            var audio = ResolvedAudio(url: url,
                                      sourceLabel: "B站音源",
                                      qualityLabel: resolved.qualityLabel,
                                      autoBiliBvid: bvid,
                                      autoBiliCid: match.page.cid,
                                      autoBiliTitle: infoTitle)
            // 同一音訊流的備用 CDN 地址（原版 candidateUrls / fallbackCandidates）
            audio.alternates = resolved.urls.dropFirst().map {
                ResolvedAudio(url: $0,
                              sourceLabel: "B站音源",
                              qualityLabel: resolved.qualityLabel,
                              biliCid: resolved.cid,
                              autoBiliBvid: bvid,
                              autoBiliCid: match.page.cid,
                              autoBiliTitle: infoTitle)
            }
            autoBiliAudioCache["\(key):\(bvid)"] = (audio: audio, at: Date())
            return audio
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - 播放失敗處理
    /// AVPlayer 載入 / 播放中斷（常見於 URL 過期）：對齊原版 PlaybackUrlRefresher。
    /// 1. 若有備用候選流，直接嘗試下一個備用候選；
    /// 2. 否則重新解析當前曲目地址（若正在播放 B 站自動換源候選，則排除該候選重新匹配；B 站曲目/本地曲目重新解析自身）；
    /// 3. 重新整理成功從原位置續播；失敗則按失敗策略自動下一首。
    private func handlePlaybackFailed(_ reason: String) {
        guard let track = currentTrack else { return }
        if Task.isCancelled { return }
        let position = max(0, positionMs)
        let key = trackKey(track)
        let generation = beginPlayIntent()
        startTask = Task { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            // 1. 備用候選流（原版 fallbackCandidates）
            if var backups = self.backupStreams[key], !backups.isEmpty {
                let next = backups.removeFirst()
                self.backupStreams[key] = backups
                self.consecutivePlayFailures = 0
                _ = await self.applyResolution(track: track, audio: next, startAtMs: position,
                                               shouldPlay: true, preserveBackup: true,
                                               generation: generation)
                if self.ltw.isInRoom, self.isController, let cur = self.currentTrack {
                    self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                          positionMs: self.positionMs, shouldPlay: true,
                                          repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
                }
                return
            }
            // 2. 重新整理：重新解析（每首歌只重新整理一次，避免死迴圈）
            if self.refreshAttempts < 1 {
                self.refreshAttempts += 1
                let failedBili = self.activeAutoBiliCandidate[key]?.bvid
                if let failedBili {
                    self.autoBiliAudioCache["\(key):\(failedBili)"] = nil
                    if self.autoBiliCache[key]?.bvid == failedBili { self.autoBiliCache[key] = nil }
                }
                // 重新整理時不重用離線下載檔（可能正是它損壞），改解析線上音源。
                let result = await self.resolveStream(for: track, failedBiliCandidate: failedBili,
                                                      allowDownloadedFile: false)
                if case .success(let audio) = result, !Task.isCancelled,
                   self.isCurrentGeneration(generation) {
                    self.consecutivePlayFailures = 0
                    _ = await self.applyResolution(track: track, audio: audio, startAtMs: position,
                                                   shouldPlay: true, generation: generation)
                    if self.ltw.isInRoom, self.isController, let cur = self.currentTrack {
                        self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                              positionMs: self.positionMs, shouldPlay: true,
                                              repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
                    }
                    return
                }
            }
            guard !Task.isCancelled else { return }
            // 3. 重新整理失敗 → 連續失敗計數 + 自動下一首 / 停止
            self.consecutivePlayFailures += 1
            self.statusMessage = "播放失敗：\(reason)"
            await self.advanceAfterFailure(shouldPlay: true)
        }
    }

    /// 原版 resolvePlaybackFailureAdvanceAction + MAX_CONSECUTIVE_FAILURES：
    /// 無法播放時自動切到下一首（僅在列表迴圈且位於末尾時回到開頭），連續失敗達到上限（10 次）則停止。
    private func advanceAfterFailure(shouldPlay: Bool) async {
        if ltw.isInRoom && !isController {
            // 聽眾端等待房主推進，不自行切歌
            isPlaying = false
            return
        }
        if consecutivePlayFailures >= AutoSourceSwitch.maxConsecutiveFailures {
            statusMessage = "連續播放失敗次數過多，已停止播放"
            engine.pause()
            isPlaying = false
            return
        }
        guard !queue.isEmpty else { return }
        let canWrap = repeatMode == 2 && queue.count > 1
        let next: Int?
        if currentIndex < queue.count - 1 {
            next = currentIndex + 1
        } else if canWrap {
            next = 0
        } else {
            next = nil
        }
        guard let nextIndex = next, nextIndex != currentIndex, nextIndex < queue.count else {
            engine.pause()
            isPlaying = false
            return
        }
        let generation = beginPlayIntent()
        currentIndex = nextIndex
        guard let nextTrack = currentTrack else { return }
        startTask = Task { [weak self] in
            guard let self else { return }
            let ok = await self.startLocal(track: nextTrack, startAtMs: 0,
                                           shouldPlay: shouldPlay,
                                           generation: generation)
            guard ok, self.isCurrentGeneration(generation),
                  self.ltw.isInRoom, let cur = self.currentTrack else { return }
            self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                  positionMs: 0, shouldPlay: shouldPlay,
                                  repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
        }
    }

    /// 播放一批網易雲歌曲（歌單/排行榜/搜尋結果/每日推薦/私人漫遊）
    func play(songs: [NeteaseSong], startAt index: Int = 0) async {
        guard !songs.isEmpty else { return }
        queue = songs.map { $0.track }
        currentIndex = min(max(0, index), queue.count - 1)
        recordRecent(songs: songs, index: currentIndex)
        guard let track = currentTrack else { return }
        let generation = beginPlayIntent()
        startTask = Task { [weak self] in
            guard let self else { return }
            let ok = await self.startLocal(track: track, startAtMs: 0, shouldPlay: true,
                                           generation: generation)
            guard ok, self.isCurrentGeneration(generation),
                  self.ltw.isInRoom, let cur = self.currentTrack else { return }
            self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                  positionMs: 0, shouldPlay: true,
                                  repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
        }
    }

    /// 記錄到「繼續播放」（UserDefaults 持久化）
    private func recordRecent(songs: [NeteaseSong], index: Int) {
        guard index >= 0, index < songs.count else { return }
        let current = songs[index]
        let item = RecentPlay(
            id: String(current.id),
            title: current.name,
            subtitle: current.artistText,
            coverUrl: current.coverUrl ?? songs.first?.coverUrl,
            songs: songs,
            index: index
        )
        recentPlays.removeAll { $0.id == item.id }
        recentPlays.insert(item, at: 0)
        if recentPlays.count > 6 { recentPlays = Array(recentPlays.prefix(6)) }
        if let data = try? JSONEncoder().encode(recentPlays) {
            UserDefaults.standard.set(data, forKey: "recent_plays")
        }
    }

    /// 播放一批 B站影片（音訊流）
    func play(bilibili videos: [BiliVideo], startAt index: Int = 0) async {
        guard !videos.isEmpty else { return }
        queue = videos.map { $0.track }
        currentIndex = min(max(0, index), queue.count - 1)
        guard let track = currentTrack else { return }
        let generation = beginPlayIntent()
        startTask = Task { [weak self] in
            guard let self else { return }
            let ok = await self.startLocal(track: track, startAtMs: 0, shouldPlay: true,
                                           generation: generation)
            guard ok, self.isCurrentGeneration(generation),
                  self.ltw.isInRoom, let cur = self.currentTrack else { return }
            self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                  positionMs: 0, shouldPlay: true,
                                  repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
        }
    }

    /// 播放一批 YouTube Music 歌曲
    func play(youtube items: [YouTubeTrack], startAt index: Int = 0) async {
        guard !items.isEmpty else { return }
        queue = items.map { $0.track }
        currentIndex = min(max(0, index), queue.count - 1)
        guard let track = currentTrack else { return }
        let generation = beginPlayIntent()
        startTask = Task { [weak self] in
            guard let self else { return }
            let ok = await self.startLocal(track: track, startAtMs: 0, shouldPlay: true,
                                           generation: generation)
            guard ok, self.isCurrentGeneration(generation),
                  self.ltw.isInRoom, let cur = self.currentTrack else { return }
            self.ltw.sendSetTrack(track: cur, queue: self.queue, currentIndex: self.currentIndex,
                                  positionMs: 0, shouldPlay: true,
                                  repeatMode: self.repeatMode, shuffleEnabled: self.shuffleEnabled)
        }
    }

    // MARK: - Spotify
    //
    // 播放限制：Spotify 官方不允許第三方 App 串流完整歌曲。
    // - 不在一起聽房間：可用 Web API Player 控制使用者自己的 Spotify 裝置
    //   （需 Premium + 有可用裝置），完整歌曲由 Spotify App 播放。
    // - 在一起聽房間：Web API 控制只會播在自己的 Spotify，無法同步給成員，
    //   因此一律走「換源播放」——歌名+歌手到網易雲/B站找同一首，同步的是
    //   換源後可在本機播放的曲目（channelId 為 netease/bilibili，欄位完整：
    //   歌名/歌手/專輯/封面/時長），其他成員（含安卓/桌面端）收到後能正確
    //   顯示並用既有解析/自動換源路徑播放。不改動 LTW 協定與既有同步路徑，
    //   同步仍走既有 sendSetTrack。

    /// 在 Spotify 播放（Web API Player 控制）。在房間內時自動改走換源同步。
    /// 帶 list 時照清單順序播：歌單用 context_uri + offset，其餘清單
    /// （收藏/搜尋）用照順序的 uris + offset，並明確關閉 Spotify 隨機。
    /// 舊版只送單首 uri 又沒關隨機，Spotify 自己的隨機/自動播放就接管，
    /// 造成「不會照順序、變成隨機」。
    /// 回傳 nil 表示成功，否則為要顯示給使用者的錯誤/提示文案。
    func playOnSpotify(_ item: SpotifyTrackItem,
                       list: [SpotifyTrackItem]? = nil,
                       startAt index: Int = 0,
                       contextUri: String? = nil) async -> String? {
        if ltw.isInRoom {
            statusMessage = "一起聽房間內改用換源播放，同步給所有成員"
            if let list, list.count > 1 {
                return await playSpotifyListViaAlternateSource(list, startAt: index)
            }
            return await playSpotifyViaAlternateSource(item)
        }
        let generation = beginPlayIntent()
        // 從清單點歌預設照順序：本 App 隨機開關一併關閉，避免兩邊不一致。
        shuffleEnabled = false
        do {
            // 避免雙重聲音：先暫停本機播放（不動佇列/一起聽狀態）
            if isPlaying {
                engine.pause()
                isPlaying = false
                refreshNowPlaying()
            }
            if let list, !list.isEmpty {
                try await spotify.playOnSpotify(items: list, startAt: index,
                                                contextUri: contextUri)
            } else {
                try await spotify.playOnSpotify(track: item)
            }
            guard isCurrentGeneration(generation) else { return nil }
            // 完整歌曲由 Spotify App 播，鎖定畫面資訊由 Spotify 提供；
            // 清掉本機 Now Playing 避免顯示錯誤曲目。
            nowPlaying.clear()
            statusMessage = "正在 Spotify 照順序播放：\(item.name)"
            return nil
        } catch {
            let message = error.localizedDescription
            if isCurrentGeneration(generation) { statusMessage = message }
            return message
        }
    }

    func spotifyRemoteToggle() async {
        do {
            if spotify.remotePlayback?.isPlaying == true {
                try await spotify.pauseSpotify()
            } else {
                // 恢復 Spotify 播放前先暫停本機，避免雙重聲音
                if isPlaying {
                    engine.pause()
                    isPlaying = false
                    refreshNowPlaying()
                }
                try await spotify.resumeSpotify()
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func spotifyRemoteNext() async {
        do { try await spotify.nextOnSpotify() }
        catch { statusMessage = error.localizedDescription }
    }

    func spotifyRemotePrevious() async {
        do { try await spotify.previousOnSpotify() }
        catch { statusMessage = error.localizedDescription }
    }

    /// 換源播放單首 Spotify 歌曲：在本 App 內聽完整版（網易雲優先，B站備援）。
    /// 只接受原曲（見匹配硬門檻）；找不到原曲就失敗，不播鋼琴版/翻唱。
    /// 在一起聽房間內會把換源後曲目同步給所有成員。
    @discardableResult
    func playSpotifyViaAlternateSource(_ item: SpotifyTrackItem) async -> String? {
        let generation = beginPlayIntent()
        shuffleEnabled = false
        statusMessage = "正在換源匹配原曲：\(item.name)…"
        guard let converted = await convertSpotifyToPlayable(item) else {
            guard isCurrentGeneration(generation) else { return nil }
            let message = "換源失敗：網易雲/B站都找不到原曲「\(item.name) - \(item.artistText)」（鋼琴版/翻唱等變體版不採用），可改用「在 Spotify 開啟」"
            statusMessage = message
            return message
        }
        // 換源期間使用者已切到別首：丟棄這次結果，不覆蓋佇列。
        guard isCurrentGeneration(generation) else { return nil }
        queue = [converted]
        currentIndex = 0
        let ok = await startLocal(track: converted, startAtMs: 0, shouldPlay: true,
                                  generation: generation)
        guard isCurrentGeneration(generation) else { return nil }
        if ok, ltw.isInRoom, let cur = currentTrack {
            ltw.sendSetTrack(track: cur, queue: queue, currentIndex: currentIndex,
                             positionMs: 0, shouldPlay: true,
                             repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        }
        if ok {
            statusMessage = ltw.isInRoom
                ? "已換源播放原曲並同步到一起聽：\(converted.name) - \(converted.artist)"
                : "已換源播放原曲：\(converted.name) - \(converted.artist)"
            return nil
        }
        return statusMessage.isEmpty ? "換源後仍無法播放" : statusMessage
    }

    /// 換源播放一整批 Spotify 歌曲（歌單/收藏）：佇列先放佔位曲目
    /// 保清單順序，只匹配點的那首就開播，不等整個歌單匹配完
    /// （舊版逐首匹配全部才播，歌單大就卡在「匹配中」聽不了；
    /// 匹配完播放啟動失敗又回傳訊息跳回同一對話框，再點換源就
    /// 整批重匹配，形成迴圈）。其餘歌曲輪到時才懶匹配
    /// （startLocal 佔位路徑），並背景預匹配接下來幾首；找不到
    /// 原曲的跳過並明說。回傳 nil 表示已開播或已在往下一首推進，
    /// 不跳對話框；整批都找不到原曲才回傳失敗文案。
    @discardableResult
    func playSpotifyListViaAlternateSource(_ items: [SpotifyTrackItem], startAt index: Int = 0) async -> String? {
        guard !items.isEmpty else { return "沒有可播放的歌曲" }
        let generation = beginPlayIntent()
        shuffleEnabled = false
        spotifyPrefetchTask?.cancel()
        spotifyPendingById = Dictionary(items.map { ($0.id, $0) },
                                        uniquingKeysWith: { first, _ in first })
        queue = items.map { spotifyAltMatchCache[$0.id] ?? $0.track }
        for item in items where spotifyAltMatchCache[item.id] != nil {
            spotifyPendingById[item.id] = nil
        }
        var i = min(max(0, index), items.count - 1)
        var skippedNames: [String] = []
        while i < items.count {
            guard isCurrentGeneration(generation) else { return nil }
            currentIndex = i
            guard let track = currentTrack else { break }
            // 只匹配/啟動這一首；失敗（無原曲或串流起不來）就往
            // 下一首，不等後面全部匹配，也不跳裝置對話框。
            let ok = await startLocal(track: track, startAtMs: 0, shouldPlay: true,
                                      generation: generation,
                                      advanceOnFailure: false)
            guard isCurrentGeneration(generation) else { return nil }
            if ok {
                if ltw.isInRoom, let cur = currentTrack {
                    // 同步給成員的佇列只放已匹配的實際音源曲目，
                    // 未匹配的 Spotify 佔位成員播不了，不送進房間。
                    let syncQueue = queue.filter { $0.channelId != SourceRegistry.spotifyId }
                    let syncIndex = syncQueue.firstIndex(where: { sameTrack($0, cur) }) ?? 0
                    ltw.sendSetTrack(track: cur, queue: syncQueue, currentIndex: syncIndex,
                                     positionMs: 0, shouldPlay: true,
                                     repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
                }
                var message = "已換源播放原曲：\(currentTrack?.name ?? items[i].name)"
                if !skippedNames.isEmpty {
                    message += "；跳過 \(skippedNames.count) 首找不到原曲/無法播放：\(skippedNames.prefix(3).joined(separator: "、"))"
                }
                statusMessage = message
                prefetchSpotifyAlternateMatches(after: i)
                return nil
            }
            skippedNames.append(items[i].name)
            i += 1
        }
        guard isCurrentGeneration(generation) else { return nil }
        let message = "換源失敗：從這首起的歌曲在網易雲/B站都找不到可播放的原曲（變體版不採用），可改用「在 Spotify 開啟」"
        statusMessage = message
        return message
    }

    /// 背景預匹配接下來幾首 Spotify 佔位（不擋當前播放、不改
    /// 狀態訊息）；新點歌會取消舊預匹配，結果只寫回仍在佇列裡
    /// 的佔位，順序不變。
    private func prefetchSpotifyAlternateMatches(after index: Int, count: Int = 3) {
        spotifyPrefetchTask?.cancel()
        let upcoming: [SpotifyTrackItem] = queue.enumerated().compactMap { idx, track in
            guard idx > index, idx <= index + count,
                  track.channelId == SourceRegistry.spotifyId else { return nil }
            return spotifyPendingById[track.audioId]
        }
        guard !upcoming.isEmpty else { return }
        spotifyPrefetchTask = Task { [weak self] in
            for item in upcoming {
                if Task.isCancelled { return }
                guard let self,
                      let converted = await self.convertSpotifyToPlayable(item)
                else { continue }
                if Task.isCancelled { return }
                self.spotifyPendingById[item.id] = nil
                if let idx = self.queue.firstIndex(where: {
                    $0.channelId == SourceRegistry.spotifyId && $0.audioId == item.id
                }) {
                    self.queue[idx] = converted
                }
            }
        }
    }

    /// 記錄換源原曲，讓愛心以 Spotify 原曲為準（收藏/同步都算原曲）。
    private func recordLikedOrigin(converted: Track, spotifyItem item: SpotifyTrackItem) {
        let origin = Track.spotify(id: item.id, name: item.name, artist: item.artistText,
                                   album: item.album, durationMs: item.durationMs,
                                   coverUrl: item.coverUrl, previewUrl: item.previewUrl)
        likedOriginByKey[favoriteKey(converted)] = origin
        persistLikedOriginMap()
    }

    /// Spotify 曲目 → 可在本機播放的原曲（網易雲優先，其次 B站）。
    /// 顯示身分保留實際音源的歌名/歌手/專輯/時長，不再用 Spotify 資訊
    /// 覆蓋——舊版覆蓋後，播到錯歌也看不出來。愛心仍以 Spotify 原曲為準
    /// （recordLikedOrigin 對映），封面優先用 Spotify 的完整封面。
    private func convertSpotifyToPlayable(_ item: SpotifyTrackItem) async -> Track? {
        if let cached = spotifyAltMatchCache[item.id] {
            recordLikedOrigin(converted: cached, spotifyItem: item)
            return cached
        }
        if let song = await matchNeteaseSong(name: item.name, artist: item.artistText,
                                             durationMs: item.durationMs,
                                             album: item.album) {
            var track = song.track
            track.coverUrl = item.coverUrl ?? song.coverUrl
            recordLikedOrigin(converted: track, spotifyItem: item)
            cacheSpotifyAltMatch(track, for: item)
            return track
        }
        // B站備援：多組查詢彙整去重（含簡體/歌手別名變體、pageSize 50），
        // 只接受通過原曲硬門檻者（核心歌名 + 歌手命中、非變體版、
        // 時長差 ≤15 秒或官方 MV 降級層）。
        var seenBvid: Set<String> = []
        var candidates: [BiliVideo] = []
        let probe = Track.spotify(id: item.id, name: item.name,
                                  artist: item.artistText, album: item.album,
                                  durationMs: item.durationMs,
                                  coverUrl: item.coverUrl,
                                  previewUrl: item.previewUrl)
        for keyword in AutoSourceSwitch.buildQueries(for: probe) {
            let trimmed = keyword.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let videos = try? await bilibili.search(keyword: trimmed, page: 1, pageSize: 50) {
                for video in videos where seenBvid.insert(video.bvid).inserted {
                    candidates.append(video)
                }
            }
        }
        let scored = candidates
            .map { (video: $0, score: biliMatchScore($0, item: item)) }
            .filter { $0.score >= AutoSourceSwitch.minAcceptScore }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return ($0.video.playCount ?? 0) > ($1.video.playCount ?? 0)
            }
        if let best = scored.first?.video {
            var track = best.track
            track.coverUrl = item.coverUrl ?? best.coverUrl
            recordLikedOrigin(converted: track, spotifyItem: item)
            cacheSpotifyAltMatch(track, for: item)
            return track
        }
        return nil
    }

    private func cacheSpotifyAltMatch(_ track: Track, for item: SpotifyTrackItem) {
        spotifyAltMatchCache[item.id] = track
        if let data = try? JSONEncoder().encode(spotifyAltMatchCache) {
            UserDefaults.standard.set(data, forKey: "spotify_alt_match_cache_v2_exact")
        }
    }

    /// 以歌名+歌手在網易雲找原曲（換源、Spotify 歌詞、愛心跨來源同步共用）。
    /// 多組關鍵字搜尋彙整去重後統一套原曲硬門檻：歌名全等/核心全等、
    /// 歌手必須命中、時長差 ≤8 秒、非變體版（鋼琴/翻唱/伴奏/Live/Remix…）。
    /// 舊版 minScore 50 + 歌名包含 40 就過、歌手不用命中，翻唱與鋼琴版
    /// 因此被選中；且分數 ≥95 就早停，真正的原曲可能還沒被搜到。
    /// 現在只在「全等歌名+歌手+時長差≤2秒」這種不可能被超越時才早停。
    private func matchNeteaseSong(name: String, artist: String, durationMs: Int?,
                                  album: String? = nil) async -> NeteaseSong? {
        var seenIds: Set<Int64> = []
        var candidates: [NeteaseSong] = []
        for keyword in Self.matchQueries(name: name, artist: artist) {
            if let songs = try? await netease.search(keyword: keyword, type: .song, limit: 20) {
                for song in songs where seenIds.insert(song.id).inserted {
                    candidates.append(song)
                }
            }
            if candidates.contains(where: {
                let r = Self.neteaseMatchScore(song: $0, name: name, artist: artist,
                                               durationMs: durationMs, album: album)
                return r.isExactOriginal && r.titleScore >= 60
                    && (r.durationDiffSec ?? Int.max) <= 2
            }) {
                break
            }
        }
        let scored = candidates.map { song in
            (song: song, result: Self.neteaseMatchScore(song: song, name: name,
                                                        artist: artist,
                                                        durationMs: durationMs,
                                                        album: album))
        }.filter { $0.result.isExactOriginal }
        return scored.max(by: { $0.result.score < $1.result.score })?.song
    }

    private static func neteaseMatchScore(song: NeteaseSong, name: String,
                                          artist: String, durationMs: Int?,
                                          album: String? = nil) -> MatchScore {
        let titleScore = titleMatchScore(candidate: song.name, target: name)
        var score = titleScore
        let artistHit = artistMatches(originArtist: artist,
                                      candidateArtists: song.artists)
        if artistHit { score += 30 }
        let variantMismatch = AutoSourceSwitch.isVariantMismatch(
            candidateText: song.name, originalTitle: name)
        if variantMismatch { score += AutoSourceSwitch.rejectedScore }
        if let album, let songAlbum = song.album,
           !normalizeForMatch(album).isEmpty,
           normalizeForMatch(album) == normalizeForMatch(songAlbum) {
            score += 10
        }
        let duration = durationMatchScore(originDurationMs: durationMs,
                                          candidateDurationMs: song.durationMs)
        score += duration.score
        return MatchScore(score: score, titleScore: titleScore,
                          artistHit: artistHit, durationDiffSec: duration.diffSec,
                          isExactOriginal: exactOriginal(
                            titleScore: titleScore, artistHit: artistHit,
                            durationDiffSec: duration.diffSec,
                            variantMismatch: variantMismatch))
    }

    /// Spotify → B站原曲評分，與網易雲自動換 B站共用 AutoSourceSwitch
    /// 硬門檻（標題含完整歌名 + 歌手、非變體版、時長差 ≤15 秒）。
    /// 舊版門檻只有 40，標題包含歌名 50 分就過，鋼琴版直接勝出。
    private func biliMatchScore(_ video: BiliVideo, item: SpotifyTrackItem) -> Int {
        let track = Track.spotify(id: item.id, name: item.name,
                                  artist: item.artistText, album: item.album,
                                  durationMs: item.durationMs,
                                  coverUrl: item.coverUrl,
                                  previewUrl: item.previewUrl)
        return AutoSourceSwitch.score(track: track, title: video.name,
                                      author: video.author,
                                      durationSec: video.durationSeconds ?? 0,
                                      extraText: "\(video.description ?? "") \(video.tags ?? "")")
    }

    /// 比對用正規化：簡體→繁體（兩邊都轉，簡繁差異消失）、
    /// 全形→半形、去重音符號，再小寫並只留英數字與漢字。
    private static func normalizeForMatch(_ text: String) -> String {
        var result = text
        for transform in ["Hans-Hant", "Fullwidth-Halfwidth", "Latin-ASCII"] {
            result = applyICUTransform(result, transform: transform)
        }
        result = result
            .replacingOccurrences(of: "妳", with: "你")
            .replacingOccurrences(of: "ㄧ", with: "一")
            .replacingOccurrences(of: "擱", with: "閣")
        return result.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    func loadLyrics(for track: Track) async {
        // 舊版只載網易雲歌詞：B 站 / YouTube / 本地曲目一律空白。
        // 現在 B 站接 CC 字幕、本地讀內嵌歌詞、YouTube 顯示暫無歌詞。
        let expectedKey = track.stableKey
        lyricsLoading = true
        defer {
            if currentTrack?.stableKey == expectedKey
                || engine.currentTrack?.stableKey == expectedKey {
                lyricsLoading = false
            }
        }
        var loaded: [LyricLine] = []
        switch track.channelId {
        case SourceRegistry.neteaseId:
            // 網易雲自動換源到 B 站音源時 track 身份仍是網易雲，歌詞照常抓原曲
            // YRC 逐字供卡拉 OK 渲染（翻譯併回各行）；無 YRC 時 parseAuto
            // 依序認 TTML / LRC。
            if let result = try? await netease.lyrics(id: track.audioId) {
                let yrc = LyricParser.parseYRC(result.yrc, translated: result.translated)
                let lrc = LyricParser.parseAuto(result.lrc, translated: result.translated)
                loaded = LyricParser.choose(yrc: yrc, lrc: lrc)
            }
        case SourceRegistry.bilibiliId:
            loaded = await bilibili.subtitleLyrics(bvid: track.audioId, cid: track.subAudioId)
        case SourceRegistry.localId:
            loaded = await local.embeddedLyrics(for: track)
        case SourceRegistry.spotifyId:
            // Spotify 無歌詞 API：以歌名+歌手匹配網易雲原曲抓歌詞
            if let matched = await matchNeteaseSong(name: track.name, artist: track.artist,
                                                    durationMs: track.durationMs),
               let result = try? await netease.lyrics(id: matched.idString) {
                let yrc = LyricParser.parseYRC(result.yrc, translated: result.translated)
                let lrc = LyricParser.parseAuto(result.lrc, translated: result.translated)
                loaded = LyricParser.choose(yrc: yrc, lrc: lrc)
            }
        default:
            loaded = []
        }
        // 競態保護：載入期間已切歌時不要把舊歌詞蓋到新曲目上
        guard currentTrack?.stableKey == expectedKey
                || engine.currentTrack?.stableKey == expectedKey else { return }
        lyrics = LyricParser.normalized(loaded)
        let idx = LyricParser.activeIndex(for: positionMs, in: lyrics)
        if idx != activeLyricIndex { activeLyricIndex = idx }
    }

    private func sameTrack(_ a: Track, _ b: Track) -> Bool {
        return a.stableKey == b.stableKey || (a.channelId == b.channelId && a.audioId == b.audioId)
    }
}

// MARK: - 最近播放（首頁「繼續播放」）
struct RecentPlay: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let coverUrl: String?
    let songs: [NeteaseSong]
    let index: Int
}

// MARK: - 多源解析結果
private enum NeteaseSingleOutcome: Sendable {
    case full(ResolvedAudio)
    case preview(ResolvedAudio)
    case requiresLogin
    case failure(NeteasePlaybackFailureReason, Bool)
    case transient(String)
    case cancelled
}

private struct ResolvedAudio: Sendable {
    var url: String
    var sourceLabel: String? = nil
    var notice: String? = nil
    /// 實際音質標籤（來源介面/音軌實際回傳值組裝）。
    var qualityLabel: String? = nil
    /// 實際音質低於使用者所選最高檔時的原因說明。
    var qualityDowngradeReason: String? = nil
    var isPreview: Bool = false
    /// 離線下載的本機檔案：不共享 URL 到一起聽房間、不跳換源提示。
    var isLocalFile: Bool = false
    var biliCid: String? = nil
    var autoBiliBvid: String? = nil
    var autoBiliCid: String? = nil
    var autoBiliTitle: String? = nil
    var alternates: [ResolvedAudio] = []
}

private struct StreamResolveFailure: Error {
    enum Kind { case transient, unconfirmed, definitive, requiresLogin, cancelled }
    let kind: Kind
    let message: String
}

private typealias StreamResolveResult = Result<ResolvedAudio, StreamResolveFailure>

// MARK: - AudioEngine 倍速橋接
//
// AudioEngine 目前未公開播放倍速 API（player 為 private），且本次
// 檔案分工不修改 AudioEngine.swift。倍速存取集中在此一處：以反射
// 取得引擎目前的 AVPlayer 並設定 rate；引擎日後提供 setRate(_:)
// 公開方法時，刪除本 extension 並改呼叫該方法即可，其餘倍速邏輯
// （暫停/續播、NowPlaying rate、房間內固定 1.0）不需更動。
extension AudioEngine {
    var avPlayerForRateControl: AVPlayer? {
        for child in Mirror(reflecting: self).children {
            if child.label == "player" {
                return child.value as? AVPlayer
            }
        }
        return nil
    }
}
