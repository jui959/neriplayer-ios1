import Foundation
import Combine
import CommonCrypto

// MARK: - B站音源
/// 對齊原版 NeriPlayer 的 Bilibili 音源：
/// 1) wbi 簽名（nav 取 img_url / sub_url，注意是任意副檔名，實際為 .png）
/// 2) 搜尋 `/x/web-interface/wbi/search/type`
/// 3) `/x/player/pagelist` 取 cid
/// 4) `/x/player/wbi/playurl`（fnval=16）取 DASH 純音訊流（按頻寬選最高音質）
/// 登入後自動帶 Cookie（SESSDATA 等）。
@MainActor
final class BilibiliAPI: ObservableObject {
    static let shared = BilibiliAPI()

    let auth = BilibiliAuth()

    /// 允許多聲道音軌（Dolby 全景聲等）。預設關：多聲道 m4s 下混到
    /// 立體聲時置中人聲可能被壓掉（「只有音樂沒有歌聲」），故預設只選
    /// 最高位元速率的立體聲軌（Hi-Res FLAC 立體聲可選）；開啟後多聲道
    /// 軌排在立體聲 AAC 之前（仍次於立體聲 FLAC）。
    @Published var allowMultichannelAudio: Bool {
        didSet { UserDefaults.standard.set(allowMultichannelAudio, forKey: "bili_allow_multichannel") }
    }
    private let session = URLSession.shared
    private var mixinKey: String?
    private var mixinFetchedAt: Date?
    private var mixinTask: Task<String, Error>?
    private var cancellables = Set<AnyCancellable>()

    private let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    private let mixinKeyEncTab: [Int] = [
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
        27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
        37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
        22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
    ]

    private init() {
        allowMultichannelAudio = UserDefaults.standard.bool(forKey: "bili_allow_multichannel")
        // 把 auth 的變化轉發給觀察 BilibiliAPI 的檢視
        auth.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &cancellables)
    }

    // MARK: - Warm up
    /// 啟動時預熱 wbi mixinKey 與裝置指紋，避免首次換源時多出一次 nav/spi 請求延遲。
    func warmUp() async {
        await auth.ensureFingerprintCookies()
        _ = try? await getMixinKey()
    }

    // MARK: - Search
    /// - Parameter duration: B站搜尋時長篩選：0 全部、1 <10 分鐘、2 10-30 分鐘、3 30-60 分鐘、4 >60 分鐘
    func search(keyword: String, page: Int = 1, pageSize: Int = 20, duration: Int = 0) async throws -> [BiliVideo] {
        // 對齊原版 BiliClient.searchVideos：search_type / keyword / order / duration / tids / page
        var params: [String: String] = [
            "search_type": "video",
            "keyword": keyword,
            "order": "totalrank",
            "tids": "0",
            "duration": String(max(0, duration)),
            "page": String(page),
            "page_size": String(pageSize)
        ]
        let data = try await wbiGet("/x/web-interface/wbi/search/type", params: params)
        try checkCode(data, fallback: "B站搜尋失敗")
        guard let d = data["data"] as? [String: Any],
              let result = d["result"] as? [[String: Any]] else { return [] }
        return result.compactMap { parseVideo($0) }
    }

    // MARK: - Stream resolution
    /// 解析 B站影片的 cid 與音訊流候選 URL（主地址 + 備用地址，按 CDN 優先順序排序）。
    /// 對齊原版 BiliClient.getAllAudioStreams：DASH 音軌（含 dolby / flac 備援），空音軌重試 3 次，
    /// 仍為空則退回 html5/mp4 整段流。
    func resolveStreams(bvid: String, cid: String? = nil) async throws -> (cid: String?, urls: [String], qualityLabel: String?) {
        // 不傳 cid 時用明文 pagelist（無需 wbi 簽名，實測約 0.09s）
        var realCid = (cid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if realCid.isEmpty {
            let pages = try await pagelist(bvid: bvid)
            guard let first = pages.first, !first.cid.isEmpty else {
                throw BiliError.server("該影片沒有可播放的分 P")
            }
            realCid = first.cid
        }

        let params = Self.dashPlayParams(bvid: bvid, cid: realCid)
        var lastData: [String: Any]?
        for attempt in 0..<3 {
            let data = try await wbiGet("/x/player/wbi/playurl", params: params)
            try checkCode(data, fallback: "獲取 B站播放地址失敗")
            guard let d = data["data"] as? [String: Any] else {
                throw BiliError.server("B站播放地址響應為空")
            }
            lastData = d
            let stream = Self.extractAudioStream(d, allowMultichannel: allowMultichannelAudio)
            if !stream.urls.isEmpty { return (realCid, stream.urls, stream.qualityLabel) }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: UInt64(250 * (attempt + 1)) * 1_000_000)
            }
        }
        // 原版 html5 備援：DASH 無音軌時按 html5/mp4 取整段流（AVPlayer 可正常出聲）
        if let html5 = try? await wbiGet("/x/player/wbi/playurl", params: [
            "bvid": bvid, "cid": realCid, "fnval": "0", "fnver": "0", "fourk": "0",
            "otype": "json", "platform": "html5", "high_quality": "1"
        ]), let d = html5["data"] as? [String: Any] {
            let urls = Self.extractDurlURLs(d)
            if !urls.isEmpty { return (realCid, urls, "B站整段流") }
        }
        if let data = lastData {
            let urls = Self.extractDurlURLs(data)
            if !urls.isEmpty { return (realCid, urls, "B站整段流") }
        }
        throw BiliError.server("該影片沒有可用的音訊流（可能需要大會員或充電）")
    }

    /// 最高音質請求：fnval=4048（DASH + Dolby + Hi-Res 等全部音軌格式），
    /// 只請求 272 拿不到 Hi-Res FLAC 軌，等於主動壓縮降級。
    static func dashPlayParams(bvid: String, cid: String) -> [String: String] {
        [
            "bvid": bvid, "cid": cid, "fnval": "4048", "fnver": "0", "fourk": "1",
            "otype": "json", "platform": "pc"
        ]
    }

    /// 提取 DASH 音訊流（dash.audio + dolby.audio + flac.audio 全部候選一起排序，
    /// 舊版只在 dash.audio 為空時才看 dolby/flac，Hi-Res 永遠選不到）。
    /// 最高音質、不壓縮優先，但避開「無人聲」坑，排序層級：
    ///   0 立體聲 FLAC（Hi-Res，id 30251 / codecs fLaC）——無損且立體聲
    ///   1 多聲道（Dolby 全景聲 30250 / ec-3）——僅 allowMultichannel 時在此層，
    ///     否則排最後備援：下混立體聲可能壓掉置中人聲
    ///   2 標準立體聲 AAC（30280/30232/30216、mp4a），層內位元速率最高者優先
    ///   3 其他音軌
    /// 回傳主地址 + 備份地址與實際音質標籤（播放頁顯示，確認沒被壓縮降級）。
    static func extractAudioStream(_ data: [String: Any],
                                   allowMultichannel: Bool) -> (urls: [String], qualityLabel: String?) {
        guard let dash = data["dash"] as? [String: Any] else { return ([], nil) }
        var tracks = dash["audio"] as? [[String: Any]] ?? []
        if let dolby = dash["dolby"] as? [String: Any],
           let audios = dolby["audio"] as? [[String: Any]] {
            tracks += audios
        }
        if let flac = dash["flac"] as? [String: Any],
           let audio = flac["audio"] as? [String: Any] {
            tracks.append(audio)
        }
        // 同一音軌可能在 dash.audio 與 dolby/flac 區塊重複出現，以 id 去重
        var seenIds = Set<Int>()
        tracks = tracks.filter { track in
            let id = (track["id"] as? NSNumber)?.intValue ?? 0
            if id == 0 { return true }
            return seenIds.insert(id).inserted
        }

        func tier(_ track: [String: Any]) -> Int {
            let id = (track["id"] as? NSNumber)?.intValue ?? 0
            let codecs = (track["codecs"] as? String ?? "").lowercased()
            let mime = (track["mimeType"] as? String ?? track["mime_type"] as? String ?? "").lowercased()
            if id == 30251 || codecs.hasPrefix("flac") || mime.contains("flac") { return 0 }
            let isMultichannel = id == 30250 || codecs.hasPrefix("ec-3") || codecs.hasPrefix("ac-3")
            if isMultichannel { return allowMultichannel ? 1 : 4 }
            if [30280, 30232, 30216].contains(id) || codecs.hasPrefix("mp4a") { return 2 }
            return 3
        }
        func bandwidth(_ track: [String: Any]) -> Int64 {
            (track["bandwidth"] as? NSNumber)?.int64Value ?? 0
        }
        let sorted = tracks.sorted { a, b in
            let ta = tier(a), tb = tier(b)
            if ta != tb { return ta < tb }
            return bandwidth(a) > bandwidth(b)
        }
        for track in sorted {
            let primary = (track["baseUrl"] as? String) ?? (track["base_url"] as? String)
            let backups = (track["backupUrl"] as? [String]) ?? (track["backup_url"] as? [String]) ?? []
            let urls = streamURLs(primary: primary, backups: backups)
            if !urls.isEmpty { return (urls, qualityLabel(for: track)) }
        }
        return ([], nil)
    }

    /// B 站音軌的實際音質標籤，例：「Hi-Res FLAC · 1411kbps」「AAC · 192kbps」。
    static func qualityLabel(for track: [String: Any]) -> String {
        let id = (track["id"] as? NSNumber)?.intValue ?? 0
        let codecs = (track["codecs"] as? String ?? "").lowercased()
        let kbps = Int(((track["bandwidth"] as? NSNumber)?.int64Value ?? 0) / 1000)
        let name: String
        if id == 30251 || codecs.hasPrefix("flac") {
            name = "Hi-Res FLAC 無損"
        } else if id == 30250 || codecs.hasPrefix("ec-3") {
            name = "Dolby 全景聲"
        } else if codecs.hasPrefix("mp4a") || [30280, 30232, 30216].contains(id) {
            name = "AAC"
        } else if !codecs.isEmpty {
            name = codecs.uppercased()
        } else {
            name = "B站音源"
        }
        return kbps > 0 ? "\(name) · \(kbps)kbps" : name
    }

    /// 相容舊介面：只返回 URL 列表（預設不允許多聲道）。
    static func extractAudioURLs(_ data: [String: Any]) -> [String] {
        extractAudioStream(data, allowMultichannel: false).urls
    }

    static func extractDurlURLs(_ data: [String: Any]) -> [String] {
        guard let durl = data["durl"] as? [[String: Any]] else { return [] }
        for item in durl {
            let primary = item["url"] as? String
            let backups = (item["backup_url"] as? [String]) ?? (item["backupUrl"] as? [String]) ?? []
            let urls = streamURLs(primary: primary, backups: backups)
            if !urls.isEmpty { return urls }
        }
        return []
    }

    /// 對齊原版 prioritizeBiliStreamUrls：去重並按 CDN 評分排序
    /// （upos-*.bilivideo.com(3) > 其他 bilivideo(2) > mountaintoys(1)）。
    static func streamURLs(primary: String?, backups: [String]) -> [String] {
        var seen = Set<String>()
        var items: [(url: String, index: Int)] = []
        for raw in [primary ?? ""] + backups {
            let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !u.isEmpty, !seen.contains(u) else { continue }
            seen.insert(u)
            items.append((u, items.count))
        }
        return items.sorted { a, b in
            let sa = streamURLScore(a.url)
            let sb = streamURLScore(b.url)
            if sa != sb { return sa > sb }
            return a.index < b.index
        }.map { $0.url }
    }

    private static func streamURLScore(_ raw: String) -> Int {
        guard let host = URL(string: raw)?.host?.lowercased() else { return 0 }
        let bilivideo = host == "bilivideo.com" || host.hasSuffix(".bilivideo.com")
            || host == "bilivideo.cn" || host.hasSuffix(".bilivideo.cn")
        if host.hasPrefix("upos-") && bilivideo { return 3 }
        if bilivideo { return 2 }
        if host == "mountaintoys.cn" || host.hasSuffix(".mountaintoys.cn") { return 1 }
        return 0
    }

    /// 相容舊介面：只返回最優 URL。
    func resolveStream(bvid: String, cid: String? = nil) async throws -> (cid: String?, url: String?) {
        let resolved = try await resolveStreams(bvid: bvid, cid: cid)
        return (resolved.cid, resolved.urls.first)
    }

    // MARK: - 影片分 P 資訊（自動換源選頁 / 多 P 影片用）
    struct VideoPageInfo {
        let cid: String
        let part: String
        let durationSec: Int
    }

    /// 輕量明文分 P 列表（`/x/player/pagelist`，無需 wbi 簽名 / mixinKey，實測 ~0.09s）：
    /// 返回每條分 P 的 cid、part 標題與時長，自動換源選頁直接用搜尋結果標題+UP 主評分即可，
    /// 省掉 `/x/web-interface/wbi/view` 的簽名與請求耗時。
    func pagelist(bvid: String) async throws -> [VideoPageInfo] {
        guard var comps = URLComponents(string: "https://api.bilibili.com/x/player/pagelist") else {
            throw BiliError.badURL
        }
        comps.queryItems = [URLQueryItem(name: "bvid", value: bvid)]
        guard let url = comps.url else { throw BiliError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(webUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let cookie = auth.cookieHeader ?? ""
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status >= 200, status < 300 else {
            throw BiliError.server("B站分P介面返回 HTTP \(status)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BiliError.badResponse
        }
        try checkCode(json, fallback: "獲取B站分P資訊失敗")
        guard let arr = json["data"] as? [[String: Any]] else { return [] }
        var pages: [VideoPageInfo] = []
        for p in arr {
            guard let c = (p["cid"] as? NSNumber)?.int64Value, c > 0 else { continue }
            let part = stripHTML(p["part"] as? String ?? "")
            let dur = parseDuration(p["duration"]) ?? 0
            pages.append(VideoPageInfo(cid: String(c), part: part, durationSec: dur))
        }
        return pages
    }

    /// 呼叫 `/x/web-interface/view` 獲取影片標題、UP 主與全部分 P（cid / 分 P 標題 / 時長）。
    func videoPages(bvid: String) async throws -> (title: String, ownerName: String, pages: [VideoPageInfo]) {
        let data = try await wbiGet("/x/web-interface/wbi/view", params: ["bvid": bvid])
        try checkCode(data, fallback: "獲取 B站影片資訊失敗")
        guard let d = data["data"] as? [String: Any] else {
            throw BiliError.server("B站影片資訊為空")
        }
        let title = stripHTML(d["title"] as? String ?? "")
        let owner = ((d["owner"] as? [String: Any])?["name"] as? String) ?? ""
        var pages: [VideoPageInfo] = []
        if let rawPages = d["pages"] as? [[String: Any]] {
            for p in rawPages {
                guard let c = (p["cid"] as? NSNumber)?.int64Value, c > 0 else { continue }
                let part = stripHTML(p["part"] as? String ?? "")
                let dur = parseDuration(p["duration"]) ?? 0
                pages.append(VideoPageInfo(cid: String(c), part: part, durationSec: dur))
            }
        }
        return (title, owner, pages)
    }

    // MARK: - Video detail（連結解析用）
    func videoDetail(bvid: String) async throws -> BiliVideo? {
        let data = try await wbiGet("/x/web-interface/wbi/view", params: ["bvid": bvid])
        try checkCode(data, fallback: "獲取 B站影片資訊失敗")
        guard let d = data["data"] as? [String: Any] else { return nil }
        let title = stripHTML(d["title"] as? String ?? "")
        let owner = (d["owner"] as? [String: Any])?["name"] as? String ?? ""
        var cover = d["pic"] as? String
        if let c = cover, c.hasPrefix("//") { cover = "https:" + c }
        let duration = parseDuration(d["duration"])
        let realBvid = d["bvid"] as? String ?? bvid
        return BiliVideo(bvid: realBvid, name: title, author: owner,
                         coverUrl: cover, durationSeconds: duration,
                         description: stripHTML(d["desc"] as? String ?? ""),
                         playCount: ((d["stat"] as? [String: Any])?["view"] as? NSNumber)?.intValue)
    }

    // MARK: - CC 字幕（當歌詞用）
    /// 取 B 站影片的 CC 字幕當歌詞：`/x/player/v2` 取得字幕列表，
    /// 優先中文（zh / ai-zh），再下載字幕 JSON（body[].from / content）。
    /// 沒有字幕時回傳空陣列（呼叫方顯示「暫無歌詞」），不拋錯。
    func subtitleLyrics(bvid: String, cid: String?) async -> [LyricLine] {
        var realCid = (cid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if realCid.isEmpty {
            realCid = (try? await pagelist(bvid: bvid))?.first?.cid ?? ""
        }
        guard !realCid.isEmpty else { return [] }
        guard let data = try? await wbiGet("/x/player/v2",
                                           params: ["bvid": bvid, "cid": realCid]),
              let d = data["data"] as? [String: Any],
              let subtitle = d["subtitle"] as? [String: Any],
              let list = subtitle["subtitles"] as? [[String: Any]],
              !list.isEmpty else { return [] }
        let preferred = list.first { item in
            let lan = (item["lan"] as? String ?? "").lowercased()
            return lan.hasPrefix("zh") || lan.contains("ai-zh")
        } ?? list.first
        guard var subtitleUrl = preferred?["subtitle_url"] as? String, !subtitleUrl.isEmpty else {
            return []
        }
        if subtitleUrl.hasPrefix("//") { subtitleUrl = "https:" + subtitleUrl }
        guard let url = URL(string: subtitleUrl) else { return [] }
        var request = URLRequest(url: url)
        request.setValue(webUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        let cookie = auth.cookieHeader ?? ""
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        guard let (body, _) = try? await session.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let items = json["body"] as? [[String: Any]] else { return [] }
        var lines: [LyricLine] = []
        for item in items {
            let from = (item["from"] as? NSNumber)?.doubleValue ?? 0
            let text = (item["content"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            lines.append(LyricLine(timeMs: Int64(max(0, from) * 1000),
                                   text: text, translation: nil))
        }
        return lines.sorted { $0.timeMs < $1.timeMs }
    }

    /// 相容舊簽名：只返回 URL
    func playUrl(bvid: String, cid: String? = nil) async throws -> String? {
        try await resolveStream(bvid: bvid, cid: cid).url
    }

    // MARK: - wbi GET
    private func wbiGet(_ path: String, params: [String: String]) async throws -> [String: Any] {
        let result = try await wbiGetOnce(path, params: params)
        let code = (result["code"] as? Int) ?? 0
        // 風控 / 簽名失效時重新整理一次 mixinKey 重試
        if code == -403 || code == -352 || code == -412 || code == 412 {
            mixinKey = nil
            mixinFetchedAt = nil
            return try await wbiGetOnce(path, params: params)
        }
        return result
    }

    private func wbiGetOnce(_ path: String, params: [String: String]) async throws -> [String: Any] {
        await auth.ensureFingerprintCookies()
        let key = try await getMixinKey()
        var p = params
        p["wts"] = String(Int(Date().timeIntervalSince1970))
        let filtered = p.mapValues { value in
            String(value.filter { !"!'()*".contains($0) })
        }
        let query = filtered.keys.sorted().compactMap { k -> String? in
            guard let v = filtered[k] else { return nil }
            return "\(encode(k))=\(encode(v))"
        }.joined(separator: "&")
        let rid = md5(query + key)
        let finalQuery = query + "&w_rid=" + rid

        guard let url = URL(string: "https://api.bilibili.com\(path)?\(finalQuery)") else {
            throw BiliError.badURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(webUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        let cookie = auth.cookieHeader ?? ""
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 412 {
            throw BiliError.server("B站觸發風控（412），請稍後重試或登入帳號")
        }
        guard status >= 200, status < 300 else {
            throw BiliError.server("B站介面返回 HTTP \(status)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BiliError.badResponse
        }
        return json
    }

    private func checkCode(_ json: [String: Any], fallback: String) throws {
        let code = (json["code"] as? Int) ?? 0
        if code != 0 {
            let msg = (json["message"] as? String) ?? (json["msg"] as? String) ?? "code=\(code)"
            throw BiliError.server("\(fallback)：\(msg)")
        }
    }

    /// 獲取 wbi mixin key（帶 30 分鐘快取 + 併發去重，避免併發換源時重複請求 nav）
    private func getMixinKey() async throws -> String {
        if let cached = mixinKey, let at = mixinFetchedAt, Date().timeIntervalSince(at) < 1800 {
            return cached
        }
        if let task = mixinTask {
            return try await task.value
        }
        let task = Task<String, Error> { [weak self] in
            guard let self else { throw BiliError.badResponse }
            return try await self.fetchMixinKey()
        }
        mixinTask = task
        defer { mixinTask = nil }
        return try await task.value
    }

    private func fetchMixinKey() async throws -> String {
        if let cached = mixinKey, let at = mixinFetchedAt, Date().timeIntervalSince(at) < 1800 {
            return cached
        }
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/nav") else {
            throw BiliError.badURL
        }
        var request = URLRequest(url: url)
        request.setValue(webUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        let cookie = auth.cookieHeader ?? ""
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let navData = json["data"] as? [String: Any],
              let wbi = navData["wbi_img"] as? [String: Any],
              let imgUrl = wbi["img_url"] as? String,
              let subUrl = wbi["sub_url"] as? String else {
            throw BiliError.badResponse
        }
        let imgKey = fileName(from: imgUrl)
        let subKey = fileName(from: subUrl)
        let raw = Array(imgKey + subKey)
        let key = String(mixinKeyEncTab.compactMap { i in
            i < raw.count ? raw[i] : nil
        }.prefix(32))
        mixinKey = key
        mixinFetchedAt = Date()
        return key
    }

    private func fileName(from urlString: String) -> String {
        guard let url = URL(string: urlString) else { return "" }
        return (url.lastPathComponent as NSString).deletingPathExtension
    }

    private func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func md5(_ s: String) -> String {
        let data = Array(s.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        var mutable = data
        CC_MD5(&mutable, CC_LONG(data.count), &digest)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Parsing
    private func parseVideo(_ dict: [String: Any]) -> BiliVideo? {
        guard let bvid = dict["bvid"] as? String, !bvid.isEmpty else { return nil }
        let rawTitle = dict["title"] as? String ?? ""
        let title = stripHTML(rawTitle)
        let author = dict["author"] as? String ?? ""
        var cover = dict["pic"] as? String
        if let c = cover, c.hasPrefix("//") { cover = "https:" + c }
        let durationSeconds = parseDuration(dict["duration"])
        return BiliVideo(bvid: bvid, name: title, author: author,
                         coverUrl: cover, durationSeconds: durationSeconds,
                         description: stripHTML(dict["description"] as? String ?? ""),
                         tags: dict["tag"] as? String,
                         playCount: (dict["play"] as? NSNumber)?.intValue)
    }

    private func parseDuration(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String {
            let parts = s.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2 { return parts[0] * 60 + parts[1] }
            if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
            if let v = Int(s) { return v }
        }
        return nil
    }

    private func stripHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Model
struct BiliVideo: Identifiable, Hashable, Sendable {
    let bvid: String
    let name: String
    let author: String
    let coverUrl: String?
    let durationSeconds: Int?
    /// 搜尋結果簡介 / 標籤（歌手驗證用；舊版直接丟棄，歌手只在簡介的
    /// 原曲上傳因此被誤殺）與播放量（同分排序用）。
    var description: String? = nil
    var tags: String? = nil
    var playCount: Int? = nil

    var id: String { bvid }

    var track: Track {
        Track.bilibili(bvid: bvid, name: name, artist: author,
                       coverUrl: coverUrl,
                       durationMs: durationSeconds.map { $0 * 1000 })
    }
}

enum BiliError: LocalizedError {
    case badURL
    case badResponse
    case server(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "B站請求地址無效"
        case .badResponse: return "B站響應解析失敗"
        case .server(let msg): return msg
        }
    }
}
