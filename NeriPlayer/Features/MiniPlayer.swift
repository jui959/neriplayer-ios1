import SwiftUI
import UIKit

/// 迷你播放欄：固定在每個 Tab 內容底部（Tab 欄之上），不遮擋底部 Tab 欄。
struct MiniPlayer: View {
    @EnvironmentObject var app: AppCoordinator
    var onExpand: () -> Void

    @State private var dragX: CGFloat = 0
    @State private var dragY: CGFloat = 0

    /// 音源徽標：自動換源/本地音源標籤，或當前曲目自身音源（B站 / YouTube）
    private var audioBadge: String? {
        if let label = app.activeAudioSourceLabel, !label.isEmpty {
            // 完整實際音源身分在播放頁顯示；迷你欄只顯示來源別，避免擠爆
            return label.components(separatedBy: " · ").first ?? label
        }
        let channel = app.currentTrack?.channelId
        if channel == SourceRegistry.bilibiliId { return "B站音源" }
        if channel == SourceRegistry.youtubeMusicId { return "YouTube" }
        if channel == SourceRegistry.spotifyId { return "Spotify 試聽" }
        return nil
    }

    /// 迷你播放欄手勢：
    /// - 左滑下一首 / 右滑上一首（帶輕微跟手位移）
    /// - 上滑展開全屏播放頁
    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .local)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dx) >= abs(dy), abs(dx) > 8 {
                    dragX = dx * 0.22
                    dragY = 0
                } else if dy < -8 {
                    dragX = 0
                    dragY = dy * 0.16
                } else {
                    dragX = 0
                    dragY = 0
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    dragX = 0
                    dragY = 0
                }
                if dy < -26 && abs(dy) > abs(dx) {
                    onExpand()
                } else if abs(dx) > 54 && abs(dx) > abs(dy) {
                    if dx < 0 { app.skipNext() } else { app.skipPrevious() }
                }
            }
    }

    var body: some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: app.currentTrack?.coverUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.gray.opacity(0.22)
                    Image(systemName: "music.note").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(app.currentTrack?.name ?? "未播放")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                MiniPlayerBadges(artist: app.currentTrack?.artist ?? "",
                                 audioBadge: audioBadge,
                                 quality: app.activeQualityLabel,
                                 notice: app.activeAudioNotice)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if app.ltw.isInRoom {
                Image(systemName: app.ltw.isController ? "crown.fill" : "person.2.fill")
                    .font(.caption)
                    .foregroundStyle(app.ltw.isConnected ? Color.accentColor : Color.orange)
                    .padding(.horizontal, 4)
            }

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                app.toggleLikeCurrent()
            } label: {
                Image(systemName: app.isCurrentLiked ? "heart.fill" : "heart")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(app.isCurrentLiked ? Color.red : Color.secondary)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(app.isCurrentLiked ? "從我喜歡的歌單移除" : "加入我喜歡的歌單")

            Button {
                app.togglePlay()
            } label: {
                Image(systemName: app.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(app.isPlaying ? "暫停" : "播放")
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 2)
        .offset(x: dragX, y: dragY)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture(perform: onExpand)
        .simultaneousGesture(swipeGesture)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("開啟播放頁")
        .accessibilityHint("左右輕掃切換歌曲，上滑展開播放頁")
    }
}

/// 給每個 Tab 的根檢視掛上迷你播放欄（safeAreaInset 放在 Tab 內容內部，
/// 位於 Tab 欄上方的安全區內，不會像掛在 TabView 上那樣蓋住底部 Tab 欄）。
struct MiniPlayerHost<Content: View>: View {
    @EnvironmentObject var app: AppCoordinator
    let onExpand: () -> Void
    let content: Content

    init(onExpand: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.onExpand = onExpand
        self.content = content()
    }

    var body: some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if app.currentTrack != nil {
                    MiniPlayer(onExpand: onExpand)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.22), value: app.currentTrack?.stableKey)
    }
}


private struct MiniPlayerBadges: View {
    let artist: String
    let audioBadge: String?
    let quality: String?
    let notice: String?

    var body: some View {
        HStack(spacing: 4) {
            Text(artist)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            if let audioBadge {
                badgeText(audioBadge, color: .pink)
            }
            if let quality, !quality.isEmpty {
                badgeText(quality, color: .accentColor)
            }
            if let notice, !notice.isEmpty {
                badgeText(notice, color: .orange)
            }
        }
    }

    private func badgeText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(color)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }
}
