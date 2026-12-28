import Combine
import Foundation
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

/// 把 AppCoordinator 的播放狀態同步到外部介面：
/// App Group 快照（Widget）、Live Activity、畫中畫歌詞。
/// 只訂閱既有 @Published，不改播放邏輯本身。
@MainActor
final class ExternalSurfacesCoordinator {
    static let shared = ExternalSurfacesCoordinator()

    private weak var coordinator: AppCoordinator?
    private var cancellables = Set<AnyCancellable>()
    private var lastSnapshot: NowPlayingSnapshot?
    private var backgroundObserver: NSObjectProtocol?

    private init() {}

    func bind(_ coordinator: AppCoordinator) {
        AppCoordinatorRegistry.shared.register(coordinator)
        guard self.coordinator !== coordinator else { return }
        self.coordinator = coordinator
        cancellables.removeAll()

        // 曲目 / 播放狀態變化 → 快照 + Widget + Live Activity + PiP 標題
        Publishers.CombineLatest3(coordinator.$queue,
                                  coordinator.$currentIndex,
                                  coordinator.$isPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in
                Task { @MainActor in self?.syncNowPlaying() }
            }
            .store(in: &cancellables)

        // 歌詞行變化 → Live Activity 與 PiP 歌詞（不重刷 Widget，避免刷爆 timeline 預算）
        coordinator.$activeLyricIndex
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncLyrics() }
            }
            .store(in: &cancellables)

        // 進背景且播放中且有歌詞 → 自動開畫中畫歌詞
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let coordinator = self.coordinator,
                      coordinator.isPlaying, !coordinator.lyrics.isEmpty
                else { return }
                PiPLyricsController.shared.start()
            }
        }

        syncNowPlaying()
    }

    private func syncNowPlaying() {
        guard let coordinator else { return }
        guard let track = coordinator.currentTrack else {
            LiveActivityManager.shared.endCurrent()
            writeSnapshot(NowPlayingSnapshot(
                title: "音理", artist: "尚未播放", coverURL: "",
                isPlaying: false, lyricLine: "", updatedAt: Date()))
            PiPLyricsController.shared.update(
                title: "", artist: "", currentLine: "", nextLine: "", isPlaying: false)
            return
        }

        let lines = LyricTextExtractor.currentAndNext(
            lyrics: coordinator.lyrics, activeIndex: coordinator.activeLyricIndex)

        writeSnapshot(NowPlayingSnapshot(
            title: track.name,
            artist: track.artist,
            coverURL: track.coverUrl ?? "",
            isPlaying: coordinator.isPlaying,
            lyricLine: lines.current,
            updatedAt: Date()))

        LiveActivityManager.shared.sync(
            trackKey: "\(track.channelId):\(track.audioId)",
            title: track.name,
            artist: track.artist,
            isPlaying: coordinator.isPlaying,
            lyricLine: lines.current)

        PiPLyricsController.shared.update(
            title: track.name, artist: track.artist,
            currentLine: lines.current, nextLine: lines.next,
            isPlaying: coordinator.isPlaying)
    }

    private func syncLyrics() {
        guard let coordinator, let track = coordinator.currentTrack else { return }
        let lines = LyricTextExtractor.currentAndNext(
            lyrics: coordinator.lyrics, activeIndex: coordinator.activeLyricIndex)
        LiveActivityManager.shared.sync(
            trackKey: "\(track.channelId):\(track.audioId)",
            title: track.name,
            artist: track.artist,
            isPlaying: coordinator.isPlaying,
            lyricLine: lines.current)
        PiPLyricsController.shared.update(
            title: track.name, artist: track.artist,
            currentLine: lines.current, nextLine: lines.next,
            isPlaying: coordinator.isPlaying)
    }

    private func writeSnapshot(_ snapshot: NowPlayingSnapshot) {
        // updatedAt 不參與去重比較，避免每次都刷 Widget timeline。
        if let last = lastSnapshot,
           last.title == snapshot.title, last.artist == snapshot.artist,
           last.coverURL == snapshot.coverURL, last.isPlaying == snapshot.isPlaying,
           last.lyricLine == snapshot.lyricLine {
            return
        }
        lastSnapshot = snapshot
        snapshot.save()
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
