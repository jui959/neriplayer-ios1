import SwiftUI
import UIKit

/// 全屏播放頁（對齊原版 NowPlayingScreen + LyricsScreen 的結構）：
/// - 頂部：收起、封面/歌詞分頁切換、一起聽狀態
/// - 中間：分頁檢視（封面頁 / 歌詞頁），由幾何尺寸約束，不會再與底部控制元件互相擠壓
/// - 底部：進度條（拖動鬆手才 seek，避免拖動時頻繁 seek/同步）+ 播放控制 + 播放佇列
struct PlayerView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var page = 0
    @State private var dragMs: Double?
    @State private var showQueue = false
    /// 網易雲留言區 sheet
    @State private var showComments = false
    /// 逐字卡拉 OK 歌詞開關（歌詞頁切換，持久化；無逐字資料時自動退回整行高亮）
    @AppStorage("karaoke_lyrics_enabled") private var karaokeEnabled = true
    /// 全屏播放頁下滑收起手勢的跟手位移
    @State private var dismissOffset: CGFloat = 0
    @State private var isPullingDown = false
    /// 愛心點按彈跳動畫
    @State private var heartScale: CGFloat = 1
    /// 新建本地歌單並加入歌曲（pendingAddTrack 為 nil 時加入目前歌曲）
    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""
    @State private var pendingAddTrack: Track?

    private var track: Track? { app.currentTrack }
    private var durationMs: Int64 { max(0, Int64(track?.durationMs ?? 0)) }

    /// 下滑收起：封面頁可全屏任意位置下拉；歌詞頁僅允許從頂部區域（含標題欄）開始下拉，
    /// 避免攔截歌詞列表的縱向滾動；橫向拖動（封面/歌詞翻頁、進度條）不觸發。
    private var pullDownGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onChanged { value in
                let dy = value.translation.height
                let dx = value.translation.width
                let allow = page == 0 || value.startLocation.y < 150
                guard allow, dy > 0, dy > abs(dx) * 1.15 else {
                    if isPullingDown {
                        isPullingDown = false
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            dismissOffset = 0
                        }
                    }
                    return
                }
                isPullingDown = true
                dismissOffset = dy
            }
            .onEnded { value in
                let dy = value.translation.height
                let dx = value.translation.width
                let shouldDismiss = isPullingDown && dy > 110 && dy > abs(dx) * 1.15
                isPullingDown = false
                if shouldDismiss {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        dismissOffset = 0
                    }
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        dismissOffset = 0
                    }
                }
            }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                playerBackground(size: geo.size)

                VStack(spacing: 0) {
                    header

                    TabView(selection: $page) {
                        coverPage(size: coverSide(geo: geo))
                            .tag(0)
                        lyricsPage
                            .tag(1)
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))

                    bottomControls
                }
                .offset(y: max(0, dismissOffset))
                .scaleEffect(1 - min(max(0, dismissOffset) / 1800, 0.08), anchor: .top)
            }
            .background(Color.black.opacity(Double(min(max(0, dismissOffset) / 500, 0.45))))
            .simultaneousGesture(pullDownGesture)
            .clipped()
        }
        .onChange(of: track?.stableKey) { _ in
            dragMs = nil
        }
        .sheet(isPresented: $showQueue) {
            queueSheet
        }
        .sheet(isPresented: $showComments) {
            CommentsView()
        }
        .alert("新建歌單", isPresented: $showNewPlaylistAlert) {
            TextField("歌單名稱", text: $newPlaylistName)
            Button("建立並加入") {
                let trackToAdd = pendingAddTrack ?? track
                _ = app.createLocalPlaylist(name: newPlaylistName, adding: trackToAdd)
                newPlaylistName = ""
                pendingAddTrack = nil
            }
            Button("取消", role: .cancel) {
                newPlaylistName = ""
                pendingAddTrack = nil
            }
        } message: {
            Text("新歌單會出現在媒體庫「我的歌單」")
        }
        .overlay(alignment: .top) {
            if !app.statusMessage.isEmpty {
                Text(app.statusMessage)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 56)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { app.statusMessage = "" }
            }
        }
        .animation(.easeInOut(duration: 0.22), value: app.statusMessage)
    }

    private func coverSide(geo: GeometryProxy) -> CGFloat {
        let w = geo.size.width - 72
        let h = geo.size.height * 0.40
        return max(160, min(min(w, h), 340))
    }

    // MARK: - Background

    @ViewBuilder
    private func playerBackground(size: CGSize) -> some View {
        ZStack {
            Color(.systemBackground)
            if let cover = track?.coverUrl, let url = URL(string: cover) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .blur(radius: 55)
                .opacity(0.38)
            }
            LinearGradient(
                colors: [Color.clear, Color(.systemBackground).opacity(0.55)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起播放頁")

            Spacer(minLength: 0)

            Picker("頁面", selection: $page) {
                Text("封面").tag(0)
                Text("歌詞").tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 150)

            Spacer(minLength: 0)

            HStack(spacing: 0) {
                if app.ltw.isInRoom {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: app.ltw.isController ? "crown.fill" : "person.2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(app.ltw.isController ? Color.orange : Color.blue)
                            .frame(width: 44, height: 44)
                        Circle()
                            .fill(app.ltw.isConnected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                            .offset(x: -10, y: 12)
                    }
                    .accessibilityLabel(app.ltw.isConnected ? "一起聽已連線" : "一起聽重連中")
                }

                // 留言區入口：非網易雲歌曲開啟後顯示不支援提示
                Button {
                    showComments = true
                } label: {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(track == nil)
                .accessibilityLabel("歌曲留言")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    // MARK: - Cover page

    private func coverPage(size: CGFloat) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 6)

            Group {
                if let cover = track?.coverUrl, let url = URL(string: cover) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        coverPlaceholder
                    }
                } else {
                    coverPlaceholder
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Color.black.opacity(0.22), radius: 22, x: 0, y: 10)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .onTapGesture(count: 2) {
                app.togglePlay()
            }
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.22)) { page = 1 }
            }

            VStack(spacing: 5) {
                Text(track?.name ?? "未在播放")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                Text(track?.artist.isEmpty == false ? (track?.artist ?? "") : "選擇一首歌開始播放")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let album = track?.album, !album.isEmpty {
                    Text(album)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 28)

            heartButton(size: 26)

            if let label = app.activeAudioSourceLabel, !label.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.semibold))
                    Text(label.hasPrefix("實際音源") ? label : "已換源：\(label)")
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.16), in: Capsule())
                .foregroundStyle(Color.accentColor)
            }

            if let quality = app.activeQualityLabel, !quality.isEmpty {
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.semibold))
                        Text(quality)
                            .font(.caption.weight(.medium))
                    }
                    if let reason = app.activeQualityDowngradeReason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
                .foregroundStyle(Color.accentColor)
            }

            if app.ltw.isInRoom {
                HStack(spacing: 6) {
                    Image(systemName: app.ltw.isController ? "crown.fill" : "person.2.fill")
                    Text("一起聽 · \(app.ltw.isController ? "房主" : "聽眾") · 房間 \(app.ltw.roomId ?? "")")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                .foregroundStyle(Color.accentColor)
            }

            Spacer(minLength: 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 愛心按鈕：已喜歡=實心紅色，未喜歡=空心；點按即時切換
    /// （本地收藏立即生效，來源同步在背景進行，不影響一起聽）。
    private func heartButton(size: CGFloat) -> some View {
        let liked = app.isCurrentLiked
        return Button {
            guard track != nil else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.45)) {
                heartScale = 1.35
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) {
                    heartScale = 1
                }
            }
            app.toggleLikeCurrent()
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(liked ? Color.red : Color.secondary)
                .scaleEffect(heartScale)
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(track == nil)
        .accessibilityLabel(liked ? "從我喜歡的歌單移除" : "加入我喜歡的歌單")
    }

    private var coverPlaceholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.62), Color.orange.opacity(0.52)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.note")
                .font(.system(size: 72, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.9))
        }
    }

    // MARK: - Lyrics page

    private var lyricsPage: some View {
        VStack(spacing: 0) {
            if let t = track {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(t.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    // 逐字卡拉 OK 開關：有逐字資料時才有感，無資料退回整行高亮
                    Button {
                        karaokeEnabled.toggle()
                    } label: {
                        Image(systemName: karaokeEnabled ? "mic.fill" : "mic.slash")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(karaokeEnabled ? Color.accentColor : Color.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(karaokeEnabled ? "關閉逐字卡拉 OK 歌詞" : "開啟逐字卡拉 OK 歌詞")
                    heartButton(size: 20)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 2)
            }

            if app.lyrics.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 34))
                        .foregroundStyle(.tertiary)
                    Text(track == nil ? "還沒有播放歌曲"
                         : (app.lyricsLoading ? "載入歌詞中…" : "暫無歌詞"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if track != nil && !app.lyricsLoading {
                        Text("純音樂或該歌曲暫未提供歌詞")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if karaokeEnabled {
                KaraokeLyricsView(
                    lines: app.lyrics,
                    activeIndex: app.activeLyricIndex,
                    positionMs: app.positionMs,
                    isPlaying: app.isPlaying,
                    playbackRate: app.playbackRate,
                    onSeek: { ms in app.seek(to: ms) }
                )
                .id(track?.stableKey ?? "none")
            } else {
                LyricsScrollView(
                    lines: app.lyrics,
                    activeIndex: app.activeLyricIndex,
                    onSeek: { ms in app.seek(to: ms) }
                )
                .id(track?.stableKey ?? "none")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom controls

    private var bottomControls: some View {
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                Slider(
                    value: Binding(
                        get: { dragMs ?? Double(app.positionMs) },
                        set: { dragMs = $0 }
                    ),
                    in: 0...max(1, Double(durationMs)),
                    onEditingChanged: { editing in
                        if !editing, let target = dragMs {
                            dragMs = nil
                            app.seek(to: Int64(max(0, target)))
                        }
                    }
                )
                .disabled(durationMs <= 0 || track == nil)

                HStack {
                    Text(formatTime(Int64(dragMs ?? Double(app.positionMs))))
                        .font(.caption2.monospacedDigit())
                    Spacer()
                    Text(formatTime(durationMs))
                        .font(.caption2.monospacedDigit())
                }
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 26)

            HStack(spacing: 0) {
                controlButton(icon: app.repeatMode == 1 ? "repeat.1" : "repeat",
                              active: app.repeatMode != 0,
                              size: 18,
                              label: repeatLabel) {
                    app.cycleRepeatMode()
                }
                .frame(maxWidth: .infinity)

                controlButton(icon: "backward.fill", active: false, size: 25, label: "上一首") {
                    app.skipPrevious()
                }
                .frame(maxWidth: .infinity)

                Button {
                    app.togglePlay()
                } label: {
                    Image(systemName: app.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(Color.primary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(app.isPlaying ? "暫停" : "播放")

                controlButton(icon: "forward.fill", active: false, size: 25, label: "下一首") {
                    app.skipNext()
                }
                .frame(maxWidth: .infinity)

                controlButton(icon: "list.bullet", active: false, size: 19, label: "播放佇列") {
                    showQueue = true
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 14)

            HStack(spacing: 10) {
                sleepTimerMenu
                    .frame(maxWidth: .infinity)
                playbackRateMenu
                    .frame(maxWidth: .infinity)
                addCurrentToPlaylistMenu
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 22)
            .padding(.top, 2)
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    // MARK: - 睡眠定時 / 倍速 / 加入歌單

    private func secondaryMenuLabel(icon: String, text: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
            Text(text)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(active ? Color.accentColor : Color.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            (active ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12)),
            in: Capsule()
        )
        .contentShape(Capsule())
    }

    private var sleepTimerLabelText: String {
        if app.sleepTimerFading { return "淡出中…" }
        if let remaining = app.sleepTimerRemainingText { return remaining }
        if app.sleepAfterCurrentTrack { return "本首後停" }
        return "睡眠定時"
    }

    private var sleepTimerMenu: some View {
        Menu {
            Section {
                Button {
                    app.cancelSleepTimer()
                } label: {
                    if app.isSleepTimerActive {
                        Text("關閉")
                    } else {
                        Label("關閉", systemImage: "checkmark")
                    }
                }
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    Button {
                        app.setSleepTimer(minutes: minutes)
                    } label: {
                        if app.sleepTimerMinutes == minutes {
                            Label("\(minutes) 分鐘", systemImage: "checkmark")
                        } else {
                            Text("\(minutes) 分鐘")
                        }
                    }
                }
                Button {
                    app.setSleepAfterCurrentTrack()
                } label: {
                    if app.sleepAfterCurrentTrack {
                        Label("播完本首停止", systemImage: "checkmark")
                    } else {
                        Text("播完本首停止")
                    }
                }
                if app.isSleepTimerActive {
                    Button(role: .destructive) {
                        app.cancelSleepTimer()
                    } label: {
                        Label("取消定時", systemImage: "xmark.circle")
                    }
                }
            } footer: {
                if app.ltw.isInRoom {
                    Text("一起聽時只暫停本機，不影響其他成員")
                } else if app.sleepTimerRemainingText != nil {
                    Text("剩餘 \(app.sleepTimerRemainingText ?? "")，到時淡出並暫停")
                }
            }
        } label: {
            secondaryMenuLabel(
                icon: app.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz",
                text: sleepTimerLabelText,
                active: app.isSleepTimerActive
            )
        }
        .accessibilityLabel("睡眠定時")
    }

    private var playbackRateMenu: some View {
        Menu {
            Section {
                ForEach(AppCoordinator.playbackRateOptions, id: \.self) { rate in
                    Button {
                        app.setPlaybackRate(rate)
                    } label: {
                        if rate == app.playbackRate {
                            Label(AppCoordinator.formatPlaybackRate(rate),
                                  systemImage: "checkmark")
                        } else {
                            Text(AppCoordinator.formatPlaybackRate(rate))
                        }
                    }
                    .disabled(app.ltw.isInRoom && rate != 1.0)
                }
            } footer: {
                if app.ltw.isInRoom {
                    Text("一起聽房間內倍速固定 1.0×，避免與成員不同步")
                }
            }
        } label: {
            secondaryMenuLabel(
                icon: "timer",
                text: AppCoordinator.formatPlaybackRate(app.playbackRate),
                active: app.playbackRate != 1.0
            )
        }
        .accessibilityLabel("播放倍速")
    }

    @ViewBuilder
    private var addCurrentToPlaylistMenu: some View {
        if let track {
            LocalPlaylistAddMenu(track: track) {
                presentNewPlaylistAlert(adding: nil)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.secondary.opacity(0.12), in: Capsule())
            .accessibilityLabel("加入歌單")
        } else {
            secondaryMenuLabel(icon: "text.badge.plus", text: "加入歌單", active: false)
                .opacity(0.45)
        }
    }

    private var repeatLabel: String {
        switch app.repeatMode {
        case 1: return "單曲迴圈"
        case 2: return "列表迴圈"
        default: return "迴圈關閉"
        }
    }

    private func controlButton(icon: String, active: Bool, size: CGFloat,
                               label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func formatTime(_ ms: Int64) -> String {
        let total = max(0, Int(ms / 1000))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// 從 Menu / contextMenu 呈現 alert 需等選單關閉，否則可能被吞掉。
    private func presentNewPlaylistAlert(adding track: Track?, dismissQueue: Bool = false) {
        pendingAddTrack = track
        newPlaylistName = ""
        if dismissQueue {
            // alert 掛在播放頁上，佇列 sheet 開著時呈現會衝突，先收起 sheet
            showQueue = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (dismissQueue ? 0.55 : 0.35)) {
            showNewPlaylistAlert = true
        }
    }

    // MARK: - Queue

    private var queueSheet: some View {
        NavigationStack {
            Group {
                if app.queue.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text("播放佇列為空").foregroundStyle(.secondary)
                    }
                } else {
                    List {
                        ForEach(Array(app.queue.enumerated()), id: \.offset) { idx, item in
                            Button {
                                app.playQueueIndex(idx)
                                showQueue = false
                            } label: {
                                HStack(spacing: 10) {
                                    if idx == app.currentIndex {
                                        Image(systemName: app.isPlaying ? "waveform" : "speaker.wave.2.fill")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 22)
                                    } else {
                                        Text("\(idx + 1)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .frame(width: 22)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.subheadline)
                                            .foregroundStyle(idx == app.currentIndex ? Color.accentColor : Color.primary)
                                            .lineLimit(1)
                                        Text(item.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    if let d = item.durationMs, d > 0 {
                                        Text(formatTime(Int64(d)))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    app.playNext(item)
                                } label: {
                                    Label("下一首播放", systemImage: "forward.fill")
                                }
                                Button {
                                    app.enqueue(item)
                                } label: {
                                    Label("加入佇列", systemImage: "plus.circle")
                                }
                                LocalPlaylistAddMenu(track: item) {
                                    presentNewPlaylistAlert(adding: item, dismissQueue: true)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("播放佇列（\(app.queue.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showQueue = false }
                }
            }
        }
        .swipeBackToDismiss()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Lyrics

/// 歌詞滾動檢視：行高與字號固定（高亮僅改字重/顏色/縮放，不改變佈局），
/// 僅噹噹前歌詞行變化時平滑滾動到中間，避免反覆跳動/錯位。
private struct LyricsScrollView: View {
    let lines: [LyricLine]
    let activeIndex: Int?
    let onSeek: (Int64) -> Void

    @State private var lastScrolledIndex: Int?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                        lyricRow(idx: idx, line: line)
                            .id(idx)
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 150)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                scroll(proxy: proxy, to: activeIndex, animated: false)
            }
            .onChange(of: activeIndex) { newIndex in
                scroll(proxy: proxy, to: newIndex, animated: true)
            }
        }
    }

    private func scroll(proxy: ScrollViewProxy, to index: Int?, animated: Bool) {
        guard let index, index >= 0, index < lines.count else { return }
        guard lastScrolledIndex != index else { return }
        lastScrolledIndex = index
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeInOut(duration: 0.38)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            } else {
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }

    private func lyricRow(idx: Int, line: LyricLine) -> some View {
        let active = idx == activeIndex
        return VStack(alignment: .leading, spacing: 4) {
            Text(line.text)
                .font(.system(size: 19, weight: active ? .bold : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary.opacity(0.72))
                .scaleEffect(active ? 1.05 : 1.0, anchor: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let tr = line.translation, !tr.isEmpty {
                Text(tr)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(active ? Color.primary.opacity(0.72) : Color.secondary.opacity(0.52))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { onSeek(line.timeMs) }
        .animation(.easeInOut(duration: 0.2), value: active)
    }
}
