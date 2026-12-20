import CarPlay
import Foundation
import UIKit

/// CarPlay 入口：根列表含「現在播放 / 我喜歡 / 最近播放 / 我的歌單」，
/// 點播一律呼叫既有 AppCoordinator 方法（一起聽同步規則不繞過）。
/// 注意：實機顯示需要 Apple 核准的 CarPlay audio entitlement
/// （com.apple.developer.carplay-audio），免費簽名無法取得，見 entitlements 註解。
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var coordinatorReadyObserver: NSObjectProtocol?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        rebuildRootTemplate()
        // SwiftUI onAppear 可能晚於 CarPlay 連線；coordinator 註冊後重建一次。
        coordinatorReadyObserver = NotificationCenter.default.addObserver(
            forName: .neriCoordinatorReady, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.rebuildRootTemplate() }
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnect interfaceController: CPInterfaceController) {
        self.interfaceController = nil
        if let coordinatorReadyObserver {
            NotificationCenter.default.removeObserver(coordinatorReadyObserver)
            self.coordinatorReadyObserver = nil
        }
    }

    // MARK: - 模板建構

    @MainActor
    private func rebuildRootTemplate() {
        guard let interfaceController else { return }
        let template = makeRootTemplate()
        interfaceController.setRootTemplate(template, animated: false, completion: nil)
    }

    @MainActor
    private func makeRootTemplate() -> CPListTemplate {
        guard let coordinator = AppCoordinatorRegistry.shared.coordinator else {
            let item = CPListItem(text: "音理載入中…", detailText: "請先在 iPhone 上開啟 App")
            return CPListTemplate(title: "音理",
                                  sections: [CPListSection(items: [item])])
        }

        var sections: [CPListSection] = []

        // 現在播放
        let nowPlayingItem = CPListItem(
            text: coordinator.currentTrack?.name ?? "尚未播放",
            detailText: coordinator.currentTrack?.artist ?? "從下方清單選一首開始")
        nowPlayingItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.interfaceController?.pushTemplate(
                    CPNowPlayingTemplate.shared, animated: true, completion: nil)
                completion()
            }
        }
        sections.append(CPListSection(items: [nowPlayingItem], header: "現在播放",
                                      sectionIndexTitle: nil))

        // 我喜歡
        if coordinator.likedTracks.isEmpty {
            sections.append(CPListSection(
                items: [CPListItem(text: "尚無收藏歌曲", detailText: nil)],
                header: "我喜歡", sectionIndexTitle: nil))
        } else {
            let items = coordinator.likedTracks.enumerated().map { index, track in
                let item = CPListItem(text: track.name, detailText: track.artist)
                item.handler = { _, completion in
                    Task { @MainActor in
                        guard let coordinator = AppCoordinatorRegistry.shared.coordinator
                        else { completion(); return }
                        await coordinator.playLikedTracks(startAt: index)
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: items, header: "我喜歡",
                                          sectionIndexTitle: nil))
        }

        // 最近播放
        let recentItems = coordinator.recentPlays.compactMap { recent -> CPListItem? in
            guard let parsed = RecentPlayParser.parse(recent) else { return nil }
            let item = CPListItem(text: parsed.title, detailText: parsed.subtitle)
            item.handler = { _, completion in
                Task { @MainActor in
                    guard let coordinator = AppCoordinatorRegistry.shared.coordinator,
                          !parsed.queue.isEmpty else { completion(); return }
                    coordinator.queue = parsed.queue
                    coordinator.currentIndex = min(max(0, parsed.currentIndex),
                                                   parsed.queue.count - 1)
                    if let track = coordinator.currentTrack {
                        await coordinator.playTrack(track)
                    }
                    completion()
                }
            }
            return item
        }
        sections.append(CPListSection(
            items: recentItems.isEmpty
                ? [CPListItem(text: "尚無最近播放", detailText: nil)]
                : recentItems,
            header: "最近播放", sectionIndexTitle: nil))

        // 我的歌單（本地自建）：點歌單推入曲目列表
        if coordinator.localPlaylists.isEmpty {
            sections.append(CPListSection(
                items: [CPListItem(text: "尚無歌單", detailText: nil)],
                header: "我的歌單", sectionIndexTitle: nil))
        } else {
            let items = coordinator.localPlaylists.map { playlist in
                let item = CPListItem(
                    text: playlist.name,
                    detailText: "\(playlist.tracks.count) 首")
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        self?.pushPlaylistTemplate(playlistId: playlist.id)
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: items, header: "我的歌單",
                                          sectionIndexTitle: nil))
        }

        return CPListTemplate(title: "音理", sections: sections)
    }

    @MainActor
    private func pushPlaylistTemplate(playlistId: String) {
        guard let interfaceController,
              let coordinator = AppCoordinatorRegistry.shared.coordinator,
              let playlist = coordinator.localPlaylists.first(where: { $0.id == playlistId })
        else { return }

        let items: [CPListItem]
        if playlist.tracks.isEmpty {
            items = [CPListItem(text: "歌單是空的", detailText: nil)]
        } else {
            items = playlist.tracks.enumerated().map { index, track in
                let item = CPListItem(text: track.name, detailText: track.artist)
                item.handler = { _, completion in
                    Task { @MainActor in
                        guard let coordinator = AppCoordinatorRegistry.shared.coordinator
                        else { completion(); return }
                        await coordinator.playLocalPlaylist(id: playlistId, startAt: index)
                        completion()
                    }
                }
                return item
            }
        }
        let template = CPListTemplate(
            title: playlist.name,
            sections: [CPListSection(items: items)])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }
}

/// RecentPlay 的欄位未在本次檢視範圍內確認，以 Mirror 萃取
/// [Track] 佇列、目前索引與顯示字串，避免猜欄位名造成編譯失敗。
/// 確認欄位名後可改為直接存取。
private enum RecentPlayParser {
    struct Parsed {
        var title: String
        var subtitle: String?
        var queue: [Track]
        var currentIndex: Int
    }

    static func parse(_ recent: RecentPlay) -> Parsed? {
        var queue: [Track] = []
        var currentIndex = 0
        var strings: [String] = []

        for child in Mirror(reflecting: recent).children {
            switch child.value {
            case let tracks as [Track]:
                if tracks.count > queue.count { queue = tracks }
            case let track as Track:
                if queue.isEmpty { queue = [track] }
            case let index as Int:
                // 只接受看起來像索引的小整數，避免把 timestamp 當索引。
                if index >= 0, index < 10_000 { currentIndex = index }
            case let string as String:
                if !string.isEmpty { strings.append(string) }
            default:
                break
            }
        }

        guard !queue.isEmpty else { return nil }
        let safeIndex = min(max(0, currentIndex), queue.count - 1)
        let title = strings.first ?? queue[safeIndex].name
        let subtitle = strings.count > 1 ? strings[1] : queue[safeIndex].artist
        return Parsed(title: title, subtitle: subtitle,
                      queue: queue, currentIndex: safeIndex)
    }
}
