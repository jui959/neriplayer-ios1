import SwiftUI
import UIKit

/// 逐字卡拉 OK 歌詞：YRC / TTML 逐字時間軸漸進上色。
///
/// 設計要點（不破壞現有歌詞捲動）：
/// - 捲動邏輯與 PlayerView 內的 LyricsScrollView 一致：僅當前行變化時
///   平滑捲到中間，行高/字號固定，高亮不改變佈局。
/// - 只有「當前行」掛 TimelineView 做逐字進度，其餘行是靜態 Text，
///   不會整表 30fps 重繪。
/// - 播放位置由 AppCoordinator 以 4Hz 更新；當前行以錨點
///   （positionMs + 時刻 + 倍速）在兩次更新之間內插，逐字上色才平滑。
/// - 無逐字資料的行（words 為空）退回整行高亮，與舊版一致。
struct KaraokeLyricsView: View {
    let lines: [LyricLine]
    let activeIndex: Int?
    /// AppCoordinator.positionMs（4Hz 更新，作為內插錨點）
    let positionMs: Int64
    let isPlaying: Bool
    let playbackRate: Double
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

    @ViewBuilder
    private func lyricRow(idx: Int, line: LyricLine) -> some View {
        let active = idx == activeIndex
        VStack(alignment: .leading, spacing: 4) {
            if active && line.hasWordTiming {
                KaraokeActiveLine(
                    line: line,
                    positionMs: positionMs,
                    isPlaying: isPlaying,
                    playbackRate: playbackRate
                )
            } else {
                // 非當前行、或無逐字資料：整行高亮（與舊 LyricsScrollView 相同樣式）
                Text(line.text)
                    .font(.system(size: 19, weight: active ? .bold : .regular))
                    .foregroundStyle(active ? Color.primary : Color.secondary.opacity(0.72))
                    .scaleEffect(active ? 1.05 : 1.0, anchor: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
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

// MARK: - 當前行逐字渲染

/// 當前行：依逐字時間進度漸進上色（已唱 = accent、當前字依進度混色、
/// 未唱 = secondary），字重固定 bold 避免上色過程佈局跳動。
private struct KaraokeActiveLine: View {
    let line: LyricLine
    let positionMs: Int64
    let isPlaying: Bool
    let playbackRate: Double

    /// 內插錨點：最近一次 positionMs 更新時的 (位置, 時刻)
    @State private var anchorPositionMs: Int64 = 0
    @State private var anchorDate = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { context in
            Text(attributedText(at: estimatedPositionMs(now: context.date)))
                .font(.system(size: 19, weight: .bold))
                .scaleEffect(1.05, anchor: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { reanchor() }
        .onChange(of: positionMs) { _ in reanchor() }
        .onChange(of: isPlaying) { _ in reanchor() }
        .onChange(of: playbackRate) { _ in reanchor() }
    }

    private func reanchor() {
        anchorPositionMs = positionMs
        anchorDate = Date()
    }

    private func estimatedPositionMs(now: Date) -> Int64 {
        guard isPlaying else { return positionMs }
        let elapsedMs = now.timeIntervalSince(anchorDate) * 1000
        // 錨點每 250ms 重新整理一次；內插上限 600ms，避免切歌/seek 競態時衝過頭
        let interpolated = Double(anchorPositionMs)
            + min(max(elapsedMs, 0), 600) * max(playbackRate, 0)
        return Int64(interpolated)
    }

    /// 逐字組 AttributedString：多字元的逐欄位（如英文單字）內部再依
    /// 字元進度混色，對齊 upstream calculateLineProgress 的字元級進度。
    private func attributedText(at nowMs: Int64) -> AttributedString {
        var result = AttributedString()
        for word in line.words {
            if nowMs >= word.endMs {
                var sung = AttributedString(word.text)
                sung.foregroundColor = Color.accentColor
                result += sung
            } else if nowMs <= word.startMs {
                var upcoming = AttributedString(word.text)
                upcoming.foregroundColor = Color.secondary.opacity(0.72)
                result += upcoming
            } else {
                let duration = max(1, word.endMs - word.startMs)
                let progress = Double(nowMs - word.startMs) / Double(duration)
                let characters = Array(word.text)
                let sungCount = progress * Double(characters.count)
                for (index, character) in characters.enumerated() {
                    // 當前字元的混色比例：整數部分已唱完、小數部分正在唱
                    let charProgress = min(max(sungCount - Double(index), 0), 1)
                    var piece = AttributedString(String(character))
                    piece.foregroundColor = Color.secondary.opacity(0.72)
                        .blended(with: Color.accentColor, fraction: charProgress)
                    result += piece
                }
            }
        }
        return result
    }
}

// MARK: - 顏色混色

private extension Color {
    /// 依 fraction（0...1）把 self 混向 other；取不到 RGB 分量時直接回傳目標色。
    func blended(with other: Color, fraction: Double) -> Color {
        let f = min(max(fraction, 0), 1)
        if f <= 0 { return self }
        if f >= 1 { return other }
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard UIColor(self).getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              UIColor(other).getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else {
            return other
        }
        return Color(
            red: Double(r1 + (r2 - r1) * CGFloat(f)),
            green: Double(g1 + (g2 - g1) * CGFloat(f)),
            blue: Double(b1 + (b2 - b1) * CGFloat(f)),
            opacity: Double(a1 + (a2 - a1) * CGFloat(f))
        )
    }
}
