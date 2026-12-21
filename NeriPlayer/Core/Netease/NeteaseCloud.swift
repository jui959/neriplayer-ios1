import Foundation

// MARK: - 網易雲雲端硬碟（我的雲端硬碟）
//
// 對照 upstream（Android 版）:
// - 端點：weapi POST https://music.163.com/weapi/v1/cloud/get
//   params: offset / limit（NeteaseClient.getCloudSongsCancellable、
//   buildNeteaseCloudParams），需登入 Cookie。
// - 解析：NeteaseCloudMapping.parseNeteaseCloudPage —— code 301 = 登入失效，
//   data[] 每筆優先取 simpleSong（id/name/ar/al/dt），缺失時回退條目本身的
//   songId/songName/fileName/artist/album/duration/cover；count 為總數，
//   size/maxSize 為已用/總容量，hasMore 決定是否還有下一頁。
// 雲端硬碟歌曲以一般網易雲曲目（channelId = netease）播放，走既有 resolve 鏈，
// 一起聽同步方式與其他網易雲歌曲相同；列表本身是個人資料，不同步房間。

/// 雲端硬碟一頁結果。
struct NeteaseCloudPage {
    var songs: [NeteaseSong]
    /// 本頁原始條目數（翻頁 offset 推進量，含解析失敗被跳過的條目）。
    var consumed: Int
    var totalCount: Int
    var usedBytes: Int64
    var maxBytes: Int64
    var hasMore: Bool
}

enum NeteaseCloudParser {
    /// 解析 /v1/cloud/get 回應。code 301 丟 notLoggedIn，其他非 200 丟 apiError。
    static func parse(_ root: [String: Any], offset: Int) throws -> NeteaseCloudPage {
        let code = intValue(root["code"]) ?? -1
        if code == 301 { throw NeteaseError.notLoggedIn }
        guard code == 200 else {
            let message = (root["message"] as? String) ?? (root["msg"] as? String)
            throw NeteaseError.apiError(code, message)
        }
        let items = root["data"] as? [[String: Any]] ?? []
        let totalCount = max(0, intValue(root["count"]) ?? 0)
        let hasMore: Bool
        if let flag = root["hasMore"] as? Bool {
            hasMore = flag
        } else if let flag = root["hasMore"] as? NSNumber {
            hasMore = flag.boolValue
        } else {
            hasMore = !items.isEmpty && offset + items.count < totalCount
        }
        return NeteaseCloudPage(
            songs: items.compactMap(parseSong),
            consumed: items.count,
            totalCount: totalCount,
            usedBytes: max(0, int64Value(root["size"]) ?? 0),
            maxBytes: max(0, int64Value(root["maxSize"]) ?? 0),
            hasMore: hasMore)
    }

    /// 雲端硬碟條目 → NeteaseSong；simpleSong 缺失或欄位為 null 時回退條目 metadata。
    private static func parseSong(_ item: [String: Any]) -> NeteaseSong? {
        let simple = item["simpleSong"] as? [String: Any]
        guard let songId = positiveId(simple?["id"]) ?? positiveId(item["songId"]) else {
            return nil
        }
        let name = cleanString(simple?["name"])
            ?? cleanString(item["songName"])
            ?? fileBaseName(item["fileName"])
        guard let name, !name.isEmpty else { return nil }

        let albumDict = (simple?["al"] as? [String: Any])
            ?? (simple?["album"] as? [String: Any])
        let album = cleanString(albumDict?["name"]) ?? cleanString(item["album"])

        var artists = ((simple?["ar"] as? [[String: Any]])
            ?? (simple?["artists"] as? [[String: Any]]) ?? [])
            .compactMap { cleanString($0["name"]) }
        if artists.isEmpty, let fallback = cleanString(item["artist"]) {
            artists = [fallback]
        }

        let durationMs = positiveInt(simple?["dt"]) ?? positiveInt(item["duration"])
        let cover = httpsUrl(cleanString(albumDict?["picUrl"]) ?? cleanString(item["cover"]))

        return NeteaseSong(id: songId, name: name, artists: artists, album: album,
                           durationMs: durationMs, coverUrl: cover)
    }

    // MARK: - 欄位小工具（JSON null / 字串數字皆容忍）

    private static func int64Value(_ any: Any?) -> Int64? {
        if let n = any as? NSNumber { return n.int64Value }
        if let s = any as? String { return Int64(s) }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    private static func positiveId(_ any: Any?) -> Int64? {
        guard let value = int64Value(any), value > 0 else { return nil }
        return value
    }

    private static func positiveInt(_ any: Any?) -> Int? {
        guard let value = intValue(any), value > 0 else { return nil }
        return value
    }

    /// 只接受真正的非空字串（JSON null、"null" 字串視為缺失）。
    private static func cleanString(_ any: Any?) -> String? {
        guard let raw = any as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "null" else { return nil }
        return trimmed
    }

    private static func fileBaseName(_ any: Any?) -> String? {
        guard let fileName = cleanString(any) else { return nil }
        let base = (fileName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : base
    }

    private static func httpsUrl(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.hasPrefix("http://") {
            return "https://" + raw.dropFirst("http://".count)
        }
        return raw.hasPrefix("https://") ? raw : nil
    }
}
