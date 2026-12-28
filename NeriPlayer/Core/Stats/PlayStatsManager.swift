import Foundation
import Combine

// MARK: - 播放統計 / 聽歌報告
//
// 純本地記錄：每次開始播放一首歌建立一筆 PlayRecord（歌曲、歌手、曲目時長、
// 開始時間），實際聆聽時長由播放位置心跳累計（暫停不計、seek 跳過的不計、
// 倍速依實際進度計）。資料存 Application Support/PlayStats/play-history.json，
// 不上傳、不進一起聽同步（房間裡聽的歌也只記在本機）。
//
// 記錄點只有一處：AppCoordinator 既有的 engine.$currentTime sink 呼叫
// heartbeat(...)，不改播放流程本身。Spotify 遠端播放（控制 Spotify App）
// 不經本機引擎，不在統計內。

/// 一次播放紀錄。
struct PlayRecord: Codable, Identifiable, Hashable {
    var id: String
    var stableKey: String
    var channelId: String
    var audioId: String
    var name: String
    var artist: String
    var album: String?
    var coverUrl: String?
    /// 曲目本身時長（毫秒，未知為 0）。
    var durationMs: Int64
    /// 開始播放時間（epoch 毫秒）。
    var playedAtMs: Int64
    /// 實際聆聽時長（毫秒，心跳累計）。
    var listenedMs: Int64
}

/// 某段期間的彙總。
struct PlayStatsSummary: Equatable {
    var playCount: Int = 0
    var listenedMs: Int64 = 0
}

/// 排行專案（歌手或歌曲）。
struct PlayStatsRankItem: Identifiable, Equatable {
    var id: String
    var title: String
    var subtitle: String?
    var coverUrl: String?
    var playCount: Int
    var listenedMs: Int64
}

@MainActor
final class PlayStatsManager: ObservableObject {
    static let shared = PlayStatsManager()

    /// 全部紀錄（舊到新）。心跳更新 listenedMs 時節流發布，避免統計頁頻繁重繪。
    @Published private(set) var records: [PlayRecord] = []

    /// 紀錄上限：超過時剔除最舊的，避免 JSON 無限成長（約可存一年以上日常聆聽）。
    private static let maxRecords = 5000
    /// 心跳位置差在此範圍內才算實際聆聽（秒）；超過視為 seek，不計入。
    private static let maxHeartbeatDeltaSeconds: Double = 2.0

    // 目前播放 session（記憶體狀態）
    private var sessionKey: String?
    private var sessionRecordId: String?
    private var lastPositionSeconds: Double?
    private var lastPublishedListenedMs: Int64 = 0
    private var lastPersistedAt = Date.distantPast

    private init() {
        load()
    }

    // MARK: - 記錄點（AppCoordinator 心跳）

    /// 播放位置心跳：由 AppCoordinator 在 engine.currentTime 變化時呼叫。
    /// - 換歌（stableKey 變化）且正在播放 → 建立新紀錄；
    /// - 同一首歌位置由接近結尾跳回開頭（單曲迴圈 / 播完重播）→ 視為新的一次播放；
    /// - 位置小幅前進 → 累計聆聽時長；暫停（位置不動）與 seek（大幅跳躍）不計。
    func heartbeat(track: Track?, positionSeconds: Double, isPlaying: Bool,
                   durationSeconds: Double) {
        guard let track, positionSeconds.isFinite, positionSeconds >= 0 else { return }
        let key = track.stableKey

        if key != sessionKey {
            // 換歌：先把上一首的最終聆聽時長落盤，再視播放狀態開新 session。
            persistIfNeeded(force: true)
            sessionKey = key
            sessionRecordId = nil
            lastPositionSeconds = positionSeconds
            lastPublishedListenedMs = 0
            if isPlaying { beginRecord(for: track, durationSeconds: durationSeconds) }
            return
        }

        guard let last = lastPositionSeconds else {
            lastPositionSeconds = positionSeconds
            return
        }
        let delta = positionSeconds - last
        lastPositionSeconds = positionSeconds

        // 單曲迴圈 / 重播：位置從接近結尾回到開頭附近，算新的一次播放。
        let nearEnd = durationSeconds > 10 && last >= durationSeconds - 5
        if delta < -1, nearEnd, positionSeconds < 5 {
            persistIfNeeded(force: true)
            sessionRecordId = nil
            lastPublishedListenedMs = 0
            if isPlaying { beginRecord(for: track, durationSeconds: durationSeconds) }
            return
        }

        guard isPlaying else { return }
        if sessionRecordId == nil {
            // 載入時先暫停、之後才按下播放：此刻才算開始播放。
            beginRecord(for: track, durationSeconds: durationSeconds)
            return
        }
        guard delta > 0, delta <= Self.maxHeartbeatDeltaSeconds else { return }
        addListened(milliseconds: Int64(delta * 1000))
    }

    private func beginRecord(for track: Track, durationSeconds: Double) {
        let durationMs: Int64
        if let ms = track.durationMs, ms > 0 {
            durationMs = Int64(ms)
        } else if durationSeconds.isFinite, durationSeconds > 0 {
            durationMs = Int64(durationSeconds * 1000)
        } else {
            durationMs = 0
        }
        let record = PlayRecord(
            id: UUID().uuidString,
            stableKey: track.stableKey,
            channelId: track.channelId,
            audioId: track.audioId,
            name: track.name,
            artist: track.artist,
            album: track.album,
            coverUrl: track.coverUrl,
            durationMs: durationMs,
            playedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            listenedMs: 0)
        records.append(record)
        if records.count > Self.maxRecords {
            records.removeFirst(records.count - Self.maxRecords)
        }
        sessionRecordId = record.id
        lastPublishedListenedMs = 0
        persistIfNeeded(force: true)
    }

    private func addListened(milliseconds: Int64) {
        guard let recordId = sessionRecordId,
              let idx = records.lastIndex(where: { $0.id == recordId }) else { return }
        // 直接改陣列元素會觸發 @Published；累計達 5 秒才發布一次，統計頁不需秒級重新整理。
        // 未發布的增量先存在 session 暫存裡（見 pendingListenedMs）。
        pendingListenedMs += milliseconds
        let current = records[idx].listenedMs + pendingListenedMs
        if current - lastPublishedListenedMs >= 5000 {
            records[idx].listenedMs = current
            pendingListenedMs = 0
            lastPublishedListenedMs = current
            persistIfNeeded(force: false)
        }
    }

    /// 尚未併入 records 的聆聽增量（節流用）。
    private var pendingListenedMs: Int64 = 0

    /// 把暫存增量併入紀錄（換歌 / 落盤前呼叫）。
    private func flushPending() {
        guard pendingListenedMs > 0, let recordId = sessionRecordId,
              let idx = records.lastIndex(where: { $0.id == recordId }) else {
            pendingListenedMs = 0
            return
        }
        records[idx].listenedMs += pendingListenedMs
        lastPublishedListenedMs = records[idx].listenedMs
        pendingListenedMs = 0
    }

    // MARK: - 統計查詢

    func summary(since start: Date?) -> PlayStatsSummary {
        let startMs = start.map { Int64($0.timeIntervalSince1970 * 1000) }
        var result = PlayStatsSummary()
        for record in records {
            if let startMs, record.playedAtMs < startMs { continue }
            result.playCount += 1
            result.listenedMs += record.listenedMs
        }
        return result
    }

    var todaySummary: PlayStatsSummary {
        summary(since: Calendar.current.startOfDay(for: Date()))
    }

    /// 本週（行事曆週，依使用者地區的週起始日）。
    var thisWeekSummary: PlayStatsSummary {
        let start = Calendar.current.dateInterval(of: .weekOfYear, for: Date())?.start
        return summary(since: start)
    }

    var totalSummary: PlayStatsSummary {
        summary(since: nil)
    }

    /// 最常聽歌手排行（合作歌曲以「 / 」拆分，各歌手分別計次）。
    func topArtists(limit: Int = 10) -> [PlayStatsRankItem] {
        var byArtist: [String: PlayStatsRankItem] = [:]
        for record in records {
            let names = record.artist
                .components(separatedBy: " / ")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            for name in names.isEmpty ? ["未知歌手"] : names {
                var item = byArtist[name] ?? PlayStatsRankItem(
                    id: "artist:\(name)", title: name, subtitle: nil,
                    coverUrl: nil, playCount: 0, listenedMs: 0)
                item.playCount += 1
                item.listenedMs += record.listenedMs
                byArtist[name] = item
            }
        }
        return Array(byArtist.values
            .sorted { ($0.playCount, $0.listenedMs) > ($1.playCount, $1.listenedMs) }
            .prefix(limit))
    }

    /// 最常聽歌曲排行（以 stableKey 彙總，顯示最近一次的歌名/封面）。
    func topTracks(limit: Int = 10) -> [PlayStatsRankItem] {
        var byKey: [String: PlayStatsRankItem] = [:]
        for record in records {
            var item = byKey[record.stableKey] ?? PlayStatsRankItem(
                id: "track:\(record.stableKey)", title: record.name,
                subtitle: record.artist, coverUrl: record.coverUrl,
                playCount: 0, listenedMs: 0)
            item.title = record.name
            item.subtitle = record.artist
            if let cover = record.coverUrl, !cover.isEmpty { item.coverUrl = cover }
            item.playCount += 1
            item.listenedMs += record.listenedMs
            byKey[record.stableKey] = item
        }
        return Array(byKey.values
            .sorted { ($0.playCount, $0.listenedMs) > ($1.playCount, $1.listenedMs) }
            .prefix(limit))
    }

    /// 最近播放紀錄（新到舊）。
    func recentRecords(limit: Int = 30) -> [PlayRecord] {
        Array(records.suffix(limit).reversed())
    }

    func clearHistory() {
        records = []
        // 正在播放的這首不要立刻被重新記錄：保留哨兵值直到換歌。
        sessionRecordId = sessionKey == nil ? nil : "cleared-current-session"
        pendingListenedMs = 0
        lastPublishedListenedMs = 0
        persistIfNeeded(force: true)
    }

    // MARK: - 格式化

    /// 聆聽時長顯示：如「3 小時 25 分」、「42 分」、「35 秒」。
    nonisolated static func formatListened(_ ms: Int64) -> String {
        let totalSeconds = max(0, ms) / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return "\(hours) 小時 \(minutes) 分" }
        if minutes > 0 { return "\(minutes) 分" }
        return "\(seconds) 秒"
    }

    // MARK: - 持久化

    private var storeURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PlayStats", isDirectory: true)
            .appendingPathComponent("play-history.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let items = try? JSONDecoder().decode([PlayRecord].self, from: data) else {
            records = []
            return
        }
        records = items.sorted { $0.playedAtMs < $1.playedAtMs }
    }

    private func persistIfNeeded(force: Bool) {
        flushPending()
        let now = Date()
        guard force || now.timeIntervalSince(lastPersistedAt) >= 15 else { return }
        lastPersistedAt = now
        let url = storeURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}
