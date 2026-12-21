import Foundation
import AVFoundation
import CallKit
import Combine

/// Playback engine wrapping AVPlayer. No USB exclusive / bit-perfect (removed for iOS).
/// 播放鏈是純 AVPlayer：無 MTAudioProcessingTap、無 AVAudioMix、無聲道處理，
/// 因此不會有左右聲道反相抵消置中人聲的問題。EQ 尚未接入播放鏈（見下方 EQ 段），
/// 預設關閉且不影響輸出。
@MainActor
final class AudioEngine: NSObject, ObservableObject {

    @Published private(set) var isPlaying = false
    @Published var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTrack: Track?
    /// 目前實際載入的串流 URL（DLNA 投送用；含憑證的 URL 只在本機記憶體，不持久化不 log）
    private(set) var currentStreamURL: String?
    /// 使用者設定的音量（0...1）。通話降音量隻影響實際輸出（effectiveVolume），
    /// 不覆蓋這個值，通話結束後恢復到使用者原本的音量。
    @Published var volume: Float = 1.0
    /// 通話／Siri／鬧鐘等中斷期間是否自動降低音樂音量（預設開啟）。
    @Published var duckOnCallEnabled: Bool =
        UserDefaults.standard.object(forKey: "duck_on_call_enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(duckOnCallEnabled, forKey: "duck_on_call_enabled")
            if !duckOnCallEnabled { setDucked(false) }
        }
    }
    /// 目前是否處於降音量狀態（通話中或音訊被中斷）。
    @Published private(set) var isDucked = false
    @Published private(set) var eqEnabled = false
    @Published var eqBands: [Float] = Array(repeating: 0, count: 10) {
        didSet { applyEQ() }
    }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    /// Called when a track ends naturally, so the coordinator can advance the queue.
    var onTrackEnded: (() -> Void)?
    /// Called when the current item fails to load / fails mid-playback (so the coordinator can fall back to another source).
    var onPlaybackFailed: ((String) -> Void)?
    private var reportedFailure = false
    private var failureObserver: NSObjectProtocol?

    /// Suppresses sync-driven seeks triggering control events back to the server.
    var applyRemoteChange = false

    // MARK: - 通話降音量（ducking）
    /// 降音量倍率：通話期間輸出為使用者音量的 20%。
    private static let duckFactor: Float = 0.2
    private let callObserver = CXCallObserver()
    private var interruptionObserver: NSObjectProtocol?
    private var silenceHintObservation: NSKeyValueObservation?
    /// 中斷開始前是否正在播放；中斷結束且系統允許恢復時據此自動續播。
    private var wasPlayingBeforeInterruption = false
    private var volumeRampTask: Task<Void, Never>?

    /// 實際輸出音量 = 使用者音量 ×（降音量中 ? 0.2 : 1）。
    private var effectiveVolume: Float {
        volume * (isDucked ? Self.duckFactor : 1)
    }

    override init() {
        super.init()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("AudioSession setup failed: \(error)")
        }
        setupCallDucking()
    }

    /// 通話降音量是純本機行為：不通知 coordinator、不觸發一起聽的暫停同步，
    /// 房間其他成員不受影響；中斷造成本機被系統暫停時也只在本機恢復。
    private func setupCallDucking() {
        callObserver.setDelegate(self, queue: .main)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                .contains(.shouldResume)
            Task { @MainActor in
                self.handleInterruption(type: type, shouldResume: shouldResume)
            }
        }
        // Siri／其他 App 要求本 App 靜音或降低音量時（secondaryAudioShouldBeSilencedHint）
        silenceHintObservation = AVAudioSession.sharedInstance()
            .observe(\.secondaryAudioShouldBeSilencedHint, options: [.new]) { [weak self] session, _ in
                let hint = session.secondaryAudioShouldBeSilencedHint
                Task { @MainActor in
                    guard let self, self.duckOnCallEnabled else { return }
                    if hint {
                        self.setDucked(true)
                    } else if !self.hasActiveCall {
                        self.setDucked(false)
                    }
                }
            }
    }

    private var hasActiveCall: Bool {
        callObserver.calls.contains { !$0.hasEnded }
    }

    private func handleInterruption(type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if duckOnCallEnabled { setDucked(true) }
        case .ended:
            if !hasActiveCall { setDucked(false) }
            // 系統中斷期間 AVPlayer 會被系統暫停；結束且允許恢復、原本在播時自動續播。
            // 只恢復本機播放，不送一起聽同步（房間狀態本來就沒被改動）。
            if shouldResume && wasPlayingBeforeInterruption {
                try? AVAudioSession.sharedInstance().setActive(true)
                player?.play()
                isPlaying = true
            }
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }

    private func setDucked(_ ducked: Bool) {
        guard isDucked != ducked else { return }
        isDucked = ducked
        rampPlayerVolume(to: effectiveVolume)
    }

    /// 平滑調整輸出音量，避免突然變大聲／變小聲。
    private func rampPlayerVolume(to target: Float) {
        volumeRampTask?.cancel()
        guard let player else { return }
        let start = player.volume
        guard abs(start - target) > 0.01 else {
            player.volume = target
            return
        }
        volumeRampTask = Task { @MainActor [weak self] in
            let steps = 10
            for step in 1...steps {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard let self, let player = self.player else { return }
                player.volume = start + (target - start) * Float(step) / Float(steps)
            }
        }
    }

    deinit {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
    }

    // MARK: - EQ（尚未接入播放鏈）
    /// 注意：先前版本建立了一個 AVAudioUnitEQ 但從未 attach 到任何 AVAudioEngine，
    /// AVPlayer 也不經過它，所以 EQ 一直是死程式碼、不影響輸出（也不會壓掉人聲）。
    /// 已移除該節點避免誤判；eqEnabled 預設關閉、eqBands 預設全 0（平坦），
    /// 設定頁只儲存引數。日後若要用 MTAudioProcessingTap 接入，必須先驗證
    /// tap 的聲道數/取樣格式處理正確（處理錯誤會造成聲道抵消、只剩伴奏），
    /// 驗證前不要啟用。
    private func applyEQ() {
        // 未接入播放鏈：不做任何音訊處理。
    }

    func setEQEnabled(_ enabled: Bool) {
        eqEnabled = enabled
        applyEQ()
    }

    func resetEQ() {
        eqBands = Array(repeating: 0, count: 10)
    }

    // MARK: - Playback control
    /// 載入一首歌；autoplay 為 false 時只准備不自動播放（用於一起聽按遠端狀態對齊）。
    func play(track: Track, url: String, autoplay: Bool = true) {
        guard let playerItemURL = URL(string: url), let scheme = playerItemURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "file" else {
            cleanupPlayerObservers()
            self.player = nil
            self.currentTrack = track
            self.currentStreamURL = nil
            reportFailure("無效的播放地址")
            return
        }
        cleanupPlayerObservers()
        reportedFailure = false
        let item = Self.makePlayerItem(url: playerItemURL)
        let player = AVPlayer(playerItem: item)
        player.volume = effectiveVolume
        player.automaticallyWaitsToMinimizeStalling = true

        self.player = player
        self.currentTrack = track
        self.currentStreamURL = url
        self.duration = track.durationSeconds
        self.currentTime = 0

        installObservers(on: player, item: item)
        Self.selectPreferredAudioTrack(on: item)
        if autoplay {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
    }

    /// 構造 AVPlayerItem：
    /// B 站音訊流 CDN（bilivideo.com / bilivideo.cn / mountaintoys.cn / upos-*.akamaized.net）會校驗
    /// `Referer` + 瀏覽器 `User-Agent`（實測缺任一都返回 403），且 m4s 常返回 `application/octet-stream`、
    /// 副檔名 .m4s AVFoundation 也不識別。對齊安卓原版 ConditionalHttpDataSourceFactory：
    /// 注入 Referer / UA / Cookie，並透過 AVURLAsset 選項宣告 MP4 MIME 型別。
    private static func makePlayerItem(url: URL) -> AVPlayerItem {
        // YouTube 音訊流（googlevideo.com）：帶 Referer/Origin/UA 提高 CDN 相容性，
        // 音訊為 m4a/AAC（audio/mp4）時 AVFoundation 原生可播。
        if PlaybackHTTP.isYouTubeStream(url: url) {
            let headers: [String: String] = [
                "Referer": "https://music.youtube.com/",
                "Origin": "https://music.youtube.com",
                "User-Agent": PlaybackHTTP.browserUA
            ]
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers
            ])
            return AVPlayerItem(asset: asset)
        }
        guard PlaybackHTTP.isBilibiliStream(url: url) else {
            return AVPlayerItem(url: url)
        }
        var headers: [String: String] = [
            "Referer": "https://www.bilibili.com",
            "User-Agent": PlaybackHTTP.browserUA,
            "Origin": "https://www.bilibili.com"
        ]
        if let cookie = BilibiliAPI.shared.auth.cookieHeader, !cookie.isEmpty,
           !PlaybackHTTP.isBilibiliAkamaiHost(url.host) {
            headers["Cookie"] = cookie
        }
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": headers,
            "AVURLAssetOutOfBandMIMETypeKey": "video/mp4"
        ])
        return AVPlayerItem(asset: asset)
    }

    /// 多音軌資產（例如整段 mp4 含原聲＋伴奏/解說雙音軌）明確選原聲音軌，
    /// 不要依賴 AVPlayer 自動選擇——自動選擇可能落到伴奏/描述音軌，
    /// 表現為「只有音樂沒有歌聲」。單音軌資產直接跳過，不影響正常播放。
    private static func selectPreferredAudioTrack(on item: AVPlayerItem) {
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  group.options.count > 1 else { return }
            func penalty(_ option: AVMediaSelectionOption) -> Int {
                let name = option.displayName.lowercased()
                let bad = ["伴奏", "纯音乐", "純音樂", "无人声", "無人聲", "instrumental",
                           "karaoke", "off vocal", "commentary", "descriptive",
                           "audio description", "解说", "解說", "旁白"]
                return bad.contains(where: { name.contains($0) }) ? 100 : 0
            }
            let ranked = group.options.sorted { a, b in
                let pa = penalty(a), pb = penalty(b)
                if pa != pb { return pa < pb }
                // 同分時優先資產標記的預設（原聲）音軌
                return a == group.defaultOption && b != group.defaultOption
            }
            guard let best = ranked.first,
                  item.currentMediaSelection.selectedMediaOption(in: group) != best else { return }
            item.select(best, in: group)
        }
    }

    private func cleanupPlayerObservers() {
        if let timeObserver, let old = player {
            old.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        statusObserver?.invalidate()
        statusObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
        }
        failureObserver = nil
    }

    private func reportFailure(_ reason: String) {
        guard !reportedFailure else { return }
        reportedFailure = true
        isPlaying = false
        onPlaybackFailed?(reason)
    }

    private func installObservers(on player: AVPlayer, item: AVPlayerItem) {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            Task { @MainActor in self.currentTime = time.seconds }
        }

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .readyToPlay {
                Task { @MainActor in
                    guard let self else { return }
                    let d = item.duration.seconds
                    if d.isFinite && d > 0 { self.duration = d }
                }
            } else if item.status == .failed {
                let msg = item.error?.localizedDescription ?? "無法載入音訊"
                Task { @MainActor in self?.reportFailure(msg) }
            }
        }

        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let msg = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                ?? "播放中斷"
            Task { @MainActor in self?.reportFailure(msg) }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isPlaying = false
                self?.onTrackEnded?()
            }
        }
    }

    func togglePlay() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func play() {
        guard let player else { return }
        player.play()
        isPlaying = true
    }

    func pause() {
        guard let player else { return }
        player.pause()
        isPlaying = false
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = max(0, seconds)
        let time = CMTime(value: Int64(clamped * 1000), timescale: 1000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
    }

    func setVolume(_ value: Float) {
        volume = value
        volumeRampTask?.cancel()
        player?.volume = effectiveVolume
    }

    var positionMs: Int64 { Int64(currentTime * 1000) }
}

// MARK: - CXCallObserverDelegate（通話降音量）

extension AudioEngine: CXCallObserverDelegate {
    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let hasActive = callObserver.calls.contains { !$0.hasEnded }
        Task { @MainActor in
            if hasActive {
                if self.duckOnCallEnabled {
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.setDucked(true)
                }
            } else {
                self.setDucked(false)
                // 通話結束：若音樂被系統中斷暫停且原本在播，恢復本機播放與原音量。
                // 純本機行為，不觸發一起聽暫停／播放同步。
                if self.wasPlayingBeforeInterruption && self.player?.rate == 0 {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self.player?.play()
                    self.isPlaying = true
                }
                self.wasPlayingBeforeInterruption = false
            }
        }
    }
}

/// 播放流請求頭判定（對齊安卓原版 ConditionalHttpDataSourceFactory / BiliStreamUrls）
enum PlaybackHTTP {
    static let browserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    private static let biliStreamSuffixes = ["bilivideo.com", "bilivideo.cn", "mountaintoys.cn"]

    static func isBilibiliStream(url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if biliStreamSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        if host.hasSuffix("hdslb.com") || host.hasSuffix("bilibili.com") { return true }
        return isBilibiliAkamaiHost(host)
    }

    static func isYouTubeStream(url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
            || host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    static func isBilibiliAkamaiHost(_ rawHost: String?) -> Bool {
        guard let host = rawHost?.lowercased() else { return false }
        return host == "upos-hz-mirrorakam.akamaized.net"
            || (host.hasPrefix("upos-") && host.hasSuffix("akamaized.net"))
    }
}
