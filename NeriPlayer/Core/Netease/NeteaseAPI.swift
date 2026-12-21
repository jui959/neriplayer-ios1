import Foundation
import CommonCrypto
import Security

// MARK: - Song model
struct NeteaseSong: Codable, Identifiable, Hashable {
    let id: Int64
    let name: String
    let artists: [String]
    let album: String?
    let durationMs: Int?
    var coverUrl: String?

    var idString: String { String(id) }
    var artistText: String { artists.joined(separator: " / ") }

    var track: Track {
        Track.netease(id: idString, name: name, artist: artistText, album: album,
                      durationMs: durationMs, coverUrl: coverUrl)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 歌手 / 專輯詳情模型（對齊原版 NeteaseArtistDetailScreen / 專輯詳情）
struct NeteaseArtistDetail: Identifiable, Hashable {
    let id: Int64
    let name: String
    /// 大圖封面（cover / picUrl）
    let coverUrl: String?
    /// 頭像（avatar / img1v1Url）
    let avatarUrl: String?
    let alias: String?
    let briefDesc: String?
    let musicSize: Int?
    let albumSize: Int?
}

struct NeteaseAlbumSummary: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let artistName: String?
    let artistId: Int64?
    /// 曲目數（size）
    let size: Int?
    let publishTimeMs: Int64?
}

struct NeteaseAlbumDetail: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let artistName: String?
    let artistId: Int64?
    let desc: String?
    let company: String?
    let publishTimeMs: Int64?
    let trackCount: Int?
    let tracks: [NeteaseSong]
}

/// 熱門搜尋詞（/api/search/hot/detail 或 /api/search/hot）
struct HotSearchKeyword: Identifiable, Hashable {
    let word: String
    let content: String?
    let score: Int?

    var id: String { word }
}

// MARK: - 播放地址解析結果（對齊原版 NeteasePlaybackResponseParser）
enum NeteasePlaybackFailureReason: Equatable, Sendable {
    case noPermission
    case noPlayUrl
    case unknown
}

struct NeteasePlaybackStream {
    let url: String
    let level: String?
    let type: String?
    let bitrateKbps: Int?
    /// 取樣率 Hz（介面 `sr` 欄位；無損/Hi-Res 顯示用，可能缺失）。
    let sampleRateHz: Int?
    let isPreview: Bool

    /// 實際音質顯示文字，例：「超清母帶 FLAC · 24bit/192kHz」級別資訊
    /// 以介面實際回傳為準，不用請求檔位冒充。
    var qualityLabel: String {
        let tier = StreamQuality.fromApiLevel(level)
        var parts: [String] = []
        if let tier { parts.append(tier.label) }
        if let type, !type.isEmpty { parts.append(type.uppercased()) }
        if let sampleRateHz, sampleRateHz > 0 {
            let khz = Double(sampleRateHz) / 1000.0
            parts.append(khz == khz.rounded() ? "\(Int(khz))kHz" : String(format: "%.1fkHz", khz))
        }
        if let bitrateKbps, bitrateKbps > 0 { parts.append("\(bitrateKbps)kbps") }
        return parts.isEmpty ? "網易雲音源" : parts.joined(separator: " · ")
    }
}

enum NeteasePlaybackAttempt {
    case success(NeteasePlaybackStream)
    case requiresLogin
    case failure(NeteasePlaybackFailureReason, requiresPurchase: Bool)
}

// MARK: - weapi crypto (double AES-CBC + RSA)
/// 僅用於必須走 weapi 的介面（例如驗證碼登入）；網易雲 2026-12 已對驗證碼登入加風控，
/// 常規資料介面全部走明文 `/api/*` GET。
private extension Data {
    init(hex: String) {
        let hex = hex.isEmpty ? "0" : hex
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            let byte = String(hex[index..<next])
            data.append(UInt8(byte, radix: 16) ?? 0)
            index = next
        }
        self = data
    }
}

private enum NeteaseCrypto {
    private static let aesKey = "0CoJUm6Qyw8W8jud"
    private static let iv = "0102030405060708"
    private static let modulus = "00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"
    private static let pubKey = "010001"
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    static func encrypt(_ params: [String: Any]) -> (params: String, encSecKey: String)? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: params),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return nil }

        let secretKey = String((0..<16).map { _ in alphabet.randomElement()! })
        guard let first = aesEncrypt(jsonString, key: aesKey),
              let second = aesEncrypt(first, key: secretKey),
              let encSecKey = rsaEncrypt(String(secretKey.reversed())) else { return nil }
        return (second, encSecKey)
    }

    private static func aesEncrypt(_ text: String, key: String) -> String? {
        guard let keyData = key.data(using: .utf8),
              let plain = text.data(using: .utf8) else { return nil }
        let ivBytes = Array(iv.utf8)
        let keyBytes = Array(keyData)
        let plainBytes = Array(plain)

        let cryptLength = plainBytes.count + kCCBlockSizeAES128
        var cryptData = [UInt8](repeating: 0, count: cryptLength)
        var numBytesEncrypted = 0

        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionPKCS7Padding),
            keyBytes, keyBytes.count,
            ivBytes,
            plainBytes, plainBytes.count,
            &cryptData, cryptLength,
            &numBytesEncrypted
        )
        guard status == kCCSuccess else { return nil }
        return Data(cryptData.prefix(numBytesEncrypted)).base64EncodedString()
    }

    private static func rsaEncrypt(_ text: String) -> String? {
        guard let key = publicKey(),
              let data = text.data(using: .utf8),
              let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, data as CFData, nil) else { return nil }
        return (encrypted as Data).map { String(format: "%02x", $0) }.joined()
    }

    private static func publicKey() -> SecKey? {
        let modData = Data(hex: modulus)
        let expData = Data(hex: pubKey)
        let der = derSequence(derInteger(modData) + derInteger(expData))
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 2048,
            kSecAttrIsPermanent: false
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 128 { return Data([UInt8(length)]) }
        if length < 256 { return Data([0x81, UInt8(length)]) }
        return Data([0x82, UInt8(length >> 8), UInt8(length & 0xff)])
    }

    private static func derInteger(_ value: Data) -> Data {
        var body = value
        if let first = body.first, first & 0x80 != 0 {
            body = Data([0x00]) + body
        }
        return Data([0x02]) + derLength(body.count) + body
    }

    private static func derSequence(_ body: Data) -> Data {
        Data([0x30]) + derLength(body.count) + body
    }
}

// MARK: - API client
/// 網易雲資料層（2026-12 校準，對齊安卓原版 NeriPlayer 的登入方式）
///
/// 明文 GET 介面（當前穩定可用）：
///   /api/personalized/playlist          推薦歌單
///   /api/personalized/newsong           新歌速遞
///   /api/toplist/detail                 排行榜
///   /api/playlist/detail                歌單 / 雷達歌單詳情
///   /api/playlist/list                  分類歌單（探索頁）
///   /api/cloudsearch/pc                 搜尋（帶封面、歌手、專輯、歌單）
///   /api/v1/discovery/recommend/songs   每日推薦（需登入）
///   /api/v1/radio/get                   私人漫遊（可匿名）
///   /api/song/enhance/player/url/v1     播放地址（需登入）
///   /api/song/lyric                     歌詞
///   /api/login/qrcode/unikey           QR Code key
///   /api/login/qrcode/client/login     QR Code輪詢（801/802/803/800）
///
/// 登入方式（與安卓原版一致，網易雲已直接攔截明文驗證碼登入 401 ENC）：
///   1) WebView 網頁登入 https://music.163.com/m/login（手機號驗證碼/一鍵登入），捕獲 MUSIC_U
///   2) App 掃描登入
///   3) 手動貼上 Cookie
@MainActor
final class NeteaseAPI: ObservableObject {
    static let shared = NeteaseAPI()

    @Published private(set) var isLoggedIn = false
    @Published private(set) var nickname: String?
    @Published private(set) var uid: Int64?
    @Published var quality: StreamQuality {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "netease_quality") }
    }

    private let base = "https://music.163.com"
    private let session = URLSession.shared

    /// 雷達歌單（對齊安卓原版 NeteaseRadarPlaylistDefinitions）
    static let radarDefinitions: [(id: Int64, name: String)] = [
        (5_320_167_908, "時光雷達"),
        (5_362_359_247, "寶藏雷達"),
        (5_300_458_264, "新歌雷達"),
        (5_327_906_368, "樂迷雷達"),
        (5_341_776_086, "神秘雷達")
    ]

    /// 首頁佔位用的預設雷達歌單（封面載入後替換）
    static let radarDefaults: [Playlist] = radarDefinitions.map {
        Playlist(id: $0.id, name: $0.name, coverUrl: nil, playCount: nil,
                 trackCount: nil, creatorName: "私人雷達", desc: nil)
    }

    private static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private var cookie: String? {
        get { UserDefaults.standard.string(forKey: "netease_cookie") }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: "netease_cookie")
            } else {
                UserDefaults.standard.removeObject(forKey: "netease_cookie")
            }
            isLoggedIn = newValue != nil
        }
    }

    /// csrf_token 從 cookie 的 __csrf 欄位解析
    private var csrfToken: String {
        guard let cookie else { return "" }
        for item in cookie.split(separator: ";") {
            let parts = item.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "__csrf" {
                return String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }

    private init() {
        // 音質預設最高（不壓縮優先）：新安裝直接超清母帶；
        // 舊版預設是「極高」，一次性遷移把沒改過（無存值或仍是
        // 舊預設 exhigh）的偏好升到最高。遷移後使用者在設定頁
        // 改的任何檔位都會保留，不再被覆寫。
        let defaults = UserDefaults.standard
        let savedQuality = defaults.string(forKey: "netease_quality") ?? ""
        if !defaults.bool(forKey: "netease_quality_highest_migrated_v1") {
            defaults.set(true, forKey: "netease_quality_highest_migrated_v1")
            if savedQuality.isEmpty || savedQuality == StreamQuality.exhigh.rawValue {
                quality = .highest
                defaults.set(StreamQuality.highest.rawValue, forKey: "netease_quality")
            } else {
                quality = StreamQuality(rawValue: savedQuality) ?? .highest
            }
        } else {
            quality = StreamQuality(rawValue: savedQuality) ?? .highest
        }
        let c = UserDefaults.standard.string(forKey: "netease_cookie")
        isLoggedIn = c != nil
        nickname = UserDefaults.standard.string(forKey: "netease_nickname")
        let savedUid = UserDefaults.standard.object(forKey: "netease_uid") as? NSNumber
        uid = savedUid?.int64Value
    }

    // MARK: - Helpers
    private func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private func int64Value(_ any: Any?) -> Int64? {
        if let n = any as? NSNumber { return n.int64Value }
        if let s = any as? String { return Int64(s) }
        return nil
    }

    private func intValue(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    private func message(_ json: [String: Any]) -> String? {
        if let m = json["message"] as? String, !m.isEmpty { return m }
        if let m = json["msg"] as? String, !m.isEmpty { return m }
        return nil
    }

    /// 把任意形式的 Cookie（完整 header / 換行分隔 / JSON 風格）規範成 `k=v; k2=v2`
    func normalizedCookie(_ raw: String) -> String {
        var seen = Set<String>()
        var pairs: [(String, String)] = []
        let cleaned = raw.replacingOccurrences(of: "\r", with: "\n")
        let parts = cleaned.split(separator: ";").flatMap { $0.split(separator: "\n") }
        for part in parts {
            let s = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = s.firstIndex(of: "=") else { continue }
            let key = s[..<eq].trimmingCharacters(in: .whitespaces)
            let val = s[s.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !key.contains(" "), !val.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            pairs.append((key, val))
        }
        return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
    }

    /// 從登入響應裡提取帶 MUSIC_U 的 Cookie 字串
    private func extractCookieString(json: [String: Any], response: HTTPURLResponse?) -> String? {
        if let raw = json["cookie"] as? String, raw.contains("MUSIC_U") {
            return normalizedCookie(raw)
        }
        if let response, let url = response.url {
            let headers = response.allHeaderFields.reduce(into: [String: String]()) { acc, item in
                if let k = item.key as? String, let v = item.value as? String {
                    acc[k] = v
                }
            }
            var merged = normalizedCookie(cookie ?? "")
            let parsed = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
            var map: [String: String] = [:]
            for c in parsed where c.value.isEmpty == false { map[c.name] = c.value }
            // 手工解析（部分響應頭 key 大小寫 / 合併情況不同）
            for (k, v) in headers where k.lowercased() == "set-cookie" {
                for chunk in v.components(separatedBy: ",") {
                    let first = chunk.split(separator: ";").first.map(String.init) ?? ""
                    let kv = first.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        let name = kv[0].trimmingCharacters(in: .whitespaces)
                        let value = kv[1].trimmingCharacters(in: .whitespaces)
                        if !name.isEmpty, !value.isEmpty, !["expires", "path", "domain", "max-age"].contains(name.lowercased()) {
                            map[name] = value
                        }
                    }
                }
            }
            if let m = map["MUSIC_U"], !m.isEmpty {
                let extra = map.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
                let both = merged.isEmpty ? extra : extra + "; " + merged
                return normalizedCookie(both)
            }
        }
        return nil
    }

    // MARK: - Cookie management
    /// Accept either a full cookie string or just the MUSIC_U value.
    /// 儲存後立即向網易雲驗證帳號；無效 cookie 不會被當成"已登入"。
    func setCookie(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cookie = trimmed.contains("=") ? normalizedCookie(trimmed) : "MUSIC_U=\(trimmed)"
        Task { await verifyLogin() }
    }

    /// 登入頁/設定頁統一入口：儲存 Cookie 並驗證帳號，返回是否有效。
    @discardableResult
    func loginWithCookie(_ raw: String) async -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        cookie = trimmed.contains("=") ? normalizedCookie(trimmed) : "MUSIC_U=\(trimmed)"
        let ok = await verifyLogin()
        if !ok { clearCookie() }
        return ok
    }

    /// 校驗當前 cookie 是否有效；無效則清除登入態。返回是否登入有效。
    @discardableResult
    func verifyLogin() async -> Bool {
        guard cookie != nil else { isLoggedIn = false; return false }
        do {
            let data = try await apiGet("/api/w/nuser/account/get", query: ["timestamp": "\(nowMs())"])
            let account = data["account"] as? [String: Any]
            let valid = int64Value(account?["id"]) ?? 0
            guard valid != 0 else {
                clearCookie()
                return false
            }
            uid = valid
            UserDefaults.standard.set(valid, forKey: "netease_uid")
            if let name = (data["profile"] as? [String: Any])?["nickname"] as? String, !name.isEmpty {
                nickname = name
                UserDefaults.standard.set(name, forKey: "netease_nickname")
            }
            isLoggedIn = true
            return true
        } catch {
            // 網路異常時不誤刪已儲存的 Cookie
            return false
        }
    }

    func clearCookie() {
        cookie = nil
        nickname = nil
        uid = nil
        UserDefaults.standard.removeObject(forKey: "netease_nickname")
        UserDefaults.standard.removeObject(forKey: "netease_uid")
    }

    private func applyLoginCookie(_ raw: String) {
        cookie = normalizedCookie(raw)
        Task { await verifyLogin() }
    }

    // MARK: - Search（cloudsearch/pc：帶封面/歌手/專輯/歌單）
    func search(keyword: String, type: SearchCategory = .song, limit: Int = 30, offset: Int = 0) async throws -> [NeteaseSong] {
        guard type == .song else { return [] }
        let data = try await apiGet("/api/cloudsearch/pc", query: [
            "s": keyword, "type": "1", "limit": String(limit), "offset": String(offset),
            "timestamp": "\(nowMs())"
        ])
        let code = intValue(data["code"]) ?? 200
        guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
        guard let result = data["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]] else { return [] }
        return songs.compactMap { parseSong($0) }
    }

    /// 搜尋歌單 / 專輯 / 歌手，統一返回 Playlist 以便展示
    func searchCollections(keyword: String, type: SearchCategory, limit: Int = 30) async throws -> [Playlist] {
        let data = try await apiGet("/api/cloudsearch/pc", query: [
            "s": keyword, "type": String(type.rawValue), "limit": String(limit), "offset": "0",
            "timestamp": "\(nowMs())"
        ])
        let code = intValue(data["code"]) ?? 200
        guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
        guard let result = data["result"] as? [String: Any] else { return [] }
        switch type {
        case .playlist:
            let arr = result["playlists"] as? [[String: Any]] ?? []
            return arr.compactMap { parsePlaylist($0) }
        case .album:
            let arr = result["albums"] as? [[String: Any]] ?? []
            return arr.compactMap { dict -> Playlist? in
                guard let id = int64Value(dict["id"]) else { return nil }
                let name = (dict["name"] as? String ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                let pic = dict["picUrl"] as? String
                let artist = (dict["artist"] as? [String: Any])?["name"] as? String
                let count = intValue(dict["size"])
                return Playlist(id: id, name: name, coverUrl: pic, playCount: nil,
                                trackCount: count, creatorName: artist,
                                desc: (dict["company"] as? String))
            }
        case .artist:
            let arr = result["artists"] as? [[String: Any]] ?? []
            return arr.compactMap { dict -> Playlist? in
                guard let id = int64Value(dict["id"]) else { return nil }
                let name = (dict["name"] as? String ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                let pic = dict["picUrl"] as? String ?? dict["img1v1Url"] as? String
                let alias = (dict["alias"] as? [String])?.first
                return Playlist(id: id, name: name, coverUrl: pic, playCount: nil,
                                trackCount: nil, creatorName: alias, desc: nil)
            }
        default:
            return []
        }
    }

    // MARK: - 歌手詳情 / 熱門歌曲 / 專輯列表（對齊原版 NeteaseClient）
    /// 歌手詳情：明文 POST `/api/artist/head/info/get`（原版 getArtistDetail，CryptoMode.API）。
    /// 返回 `data.artist`（cover/avatar/alias/briefDesc/musicSize/albumSize），
    /// 舊形態頂層 `artist` 也相容。
    func artistDetail(id: Int64) async throws -> NeteaseArtistDetail? {
        let data = try await apiPostForm("/api/artist/head/info/get", params: ["id": String(id)])
        let code = intValue(data["code"]) ?? 200
        guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
        let artist = ((data["data"] as? [String: Any])?["artist"] as? [String: Any])
            ?? (data["artist"] as? [String: Any])
        guard let artist else { return nil }
        let alias = (artist["alias"] as? [String])?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        return NeteaseArtistDetail(
            id: int64Value(artist["id"]) ?? id,
            name: cleanText(artist["name"] as? String) ?? "",
            coverUrl: httpsUrl(artist["cover"] as? String) ?? httpsUrl(artist["picUrl"] as? String),
            avatarUrl: httpsUrl(artist["avatar"] as? String) ?? httpsUrl(artist["img1v1Url"] as? String),
            alias: (alias?.isEmpty == false) ? alias : cleanText(artist["alias"] as? String),
            briefDesc: cleanText(artist["briefDesc"] as? String),
            musicSize: intValue(artist["musicSize"]),
            albumSize: intValue(artist["albumSize"])
        )
    }

    /// 歌手熱門歌曲：明文 POST `/api/v1/artist/songs`（原版 getArtistSongs，order=hot）。
    func artistTopSongs(id: Int64, limit: Int = 50, offset: Int = 0)
        async throws -> (songs: [NeteaseSong], hasMore: Bool) {
        let data = try await apiPostForm("/api/v1/artist/songs", params: [
            "id": String(id),
            "private_cloud": "true",
            "work_type": "1",
            "order": "hot",
            "offset": String(offset),
            "limit": String(limit)
        ])
        let code = intValue(data["code"]) ?? 200
        guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
        let arr = data["songs"] as? [[String: Any]] ?? []
        let songs = arr.compactMap { parseSong($0) }
        let more = (data["more"] as? Bool) ?? false
        return (songs, more && !arr.isEmpty)
    }

    /// 歌手專輯列表：明文 POST `/api/artist/albums/{id}`（原版 getArtistAlbums）。
    /// 返回 `hotAlbums`；頂層 `artist` 用作專輯歌手名備援。
    func artistAlbums(id: Int64, limit: Int = 30, offset: Int = 0)
        async throws -> (albums: [NeteaseAlbumSummary], hasMore: Bool) {
        let data = try await apiPostForm("/api/artist/albums/\(id)", params: [
            "limit": String(limit),
            "offset": String(offset),
            "total": "true"
        ])
        let code = intValue(data["code"]) ?? 200
        guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
        let artistDict = data["artist"] as? [String: Any]
        let fallbackName = cleanText(artistDict?["name"] as? String)
        let arr = (data["hotAlbums"] as? [[String: Any]])
            ?? (data["albums"] as? [[String: Any]]) ?? []
        let albums = arr.compactMap {
            parseAlbumSummary($0, fallbackArtistName: fallbackName, fallbackArtistId: id)
        }
        let more = (data["more"] as? Bool) ?? false
        return (albums, more && !arr.isEmpty)
    }

    // MARK: - 專輯詳情
    /// 專輯詳情 + 曲目：先明文 GET `/api/album/{id}`，
    /// 失敗 / 無資料時回退 weapi `/weapi/v1/album/{id}`（原版 getAlbumDetail）。
    /// 兩者返回形態一致：頂層 `album` + `songs`。
    func albumDetail(id: Int64) async throws -> NeteaseAlbumDetail? {
        var plainDetail: NeteaseAlbumDetail?
        if let data = try? await apiGet("/api/album/\(id)", query: ["timestamp": "\(nowMs())"]) {
            plainDetail = parseAlbumDetail(data, fallbackId: id)
            if let plainDetail, !plainDetail.tracks.isEmpty {
                return plainDetail
            }
        }
        // 明文介面失敗或回空曲目時回退 weapi（原版路徑）；weapi 也拿不到曲目則用明文結果備援
        do {
            let (data, _) = try await weapiRaw(path: "/weapi/v1/album/\(id)", params: [
                "n": "100000",
                "s": "8",
                "csrf_token": csrfToken
            ])
            let code = intValue(data["code"]) ?? 200
            guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
            if let detail = parseAlbumDetail(data, fallbackId: id), !detail.tracks.isEmpty {
                return detail
            }
            return plainDetail ?? parseAlbumDetail(data, fallbackId: id)
        } catch {
            if let plainDetail { return plainDetail }
            throw error
        }
    }

    private func parseAlbumDetail(_ data: [String: Any], fallbackId: Int64) -> NeteaseAlbumDetail? {
        let code = intValue(data["code"]) ?? 200
        guard code == 200, let album = data["album"] as? [String: Any] else { return nil }
        let cover = httpsUrl(album["picUrl"] as? String) ?? httpsUrl(album["blurPicUrl"] as? String)
        let artistDict = album["artist"] as? [String: Any]
        let artistsArr = album["artists"] as? [[String: Any]] ?? []
        let artistName = cleanText(artistDict?["name"] as? String)
            ?? artistsArr.compactMap { cleanText($0["name"] as? String) }.joined(separator: " / ").nilIfEmpty
        let artistId = int64Value(artistDict?["id"]) ?? artistsArr.first.flatMap { int64Value($0["id"]) }
        let tracks = (data["songs"] as? [[String: Any]] ?? []).compactMap { dict -> NeteaseSong? in
            guard var song = parseSong(dict) else { return nil }
            if song.coverUrl == nil { song.coverUrl = cover }
            return song
        }
        return NeteaseAlbumDetail(
            id: int64Value(album["id"]) ?? fallbackId,
            name: cleanText(album["name"] as? String) ?? "",
            coverUrl: cover,
            artistName: artistName,
            artistId: artistId,
            desc: cleanText(album["description"] as? String),
            company: cleanText(album["company"] as? String),
            publishTimeMs: int64Value(album["publishTime"]),
            trackCount: intValue(album["size"]) ?? (tracks.isEmpty ? nil : tracks.count),
            tracks: tracks
        )
    }

    private func parseAlbumSummary(_ dict: [String: Any],
                                   fallbackArtistName: String?,
                                   fallbackArtistId: Int64?) -> NeteaseAlbumSummary? {
        guard let id = int64Value(dict["id"]) else { return nil }
        let name = cleanText(dict["name"] as? String) ?? ""
        guard !name.isEmpty else { return nil }
        let artistDict = dict["artist"] as? [String: Any]
        return NeteaseAlbumSummary(
            id: id,
            name: name,
            coverUrl: httpsUrl(dict["picUrl"] as? String) ?? httpsUrl(dict["blurPicUrl"] as? String),
            artistName: cleanText(artistDict?["name"] as? String) ?? fallbackArtistName,
            artistId: int64Value(artistDict?["id"]) ?? fallbackArtistId,
            size: intValue(dict["size"]),
            publishTimeMs: int64Value(dict["publishTime"])
        )
    }

    // MARK: - 熱門搜尋
    /// 熱門搜尋詞：先 `/api/search/hot/detail`（data[].searchWord/content/score），
    /// 抓不到再試 `/api/search/hot`（result.hots[].first）。
    /// 兩者都失敗返回空陣列（呼叫方只顯示搜尋歷史，不用假資料填充）。
    func hotSearchKeywords(limit: Int = 20) async -> [HotSearchKeyword] {
        if let data = try? await apiGet("/api/search/hot/detail", query: ["timestamp": "\(nowMs())"]),
           (intValue(data["code"]) ?? 200) == 200,
           let arr = data["data"] as? [[String: Any]] {
            let words = dedupedHotKeywords(arr.compactMap { dict -> HotSearchKeyword? in
                guard let word = cleanText(dict["searchWord"] as? String) else { return nil }
                return HotSearchKeyword(word: word,
                                        content: cleanText(dict["content"] as? String),
                                        score: intValue(dict["score"]))
            }, limit: limit)
            if !words.isEmpty { return words }
        }
        if let data = try? await apiGet("/api/search/hot", query: ["type": "1111", "timestamp": "\(nowMs())"]),
           (intValue(data["code"]) ?? 200) == 200,
           let result = data["result"] as? [String: Any],
           let hots = result["hots"] as? [[String: Any]] {
            return dedupedHotKeywords(hots.compactMap { dict -> HotSearchKeyword? in
                guard let word = cleanText(dict["first"] as? String) else { return nil }
                return HotSearchKeyword(word: word, content: nil, score: nil)
            }, limit: limit)
        }
        return []
    }

    private func dedupedHotKeywords(_ items: [HotSearchKeyword], limit: Int) -> [HotSearchKeyword] {
        var seen = Set<String>()
        var out: [HotSearchKeyword] = []
        for item in items where !seen.contains(item.word) {
            seen.insert(item.word)
            out.append(item)
            if out.count >= max(1, limit) { break }
        }
        return out
    }

    /// 去 HTML 標籤 + trim，空串返回 nil（搜尋結果 name 可能帶 <em> 高亮）。
    private func cleanText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    private func httpsUrl(_ raw: String?) -> String? {
        guard let s = cleanText(raw) else { return nil }
        if s.hasPrefix("http://") { return "https://" + s.dropFirst("http://".count) }
        return s
    }

    // MARK: - Play URL（對齊原版 NeteasePlaybackUrls / NeteasePlaybackResponseParser）
    /// 原版音質降級順序：從使用者所選音質起逐級向下嘗試。
    static let qualityFallbackOrder: [String] = [
        "jymaster", "sky", "jyeffect", "hires", "lossless", "exhigh", "higher", "standard"
    ]

    static func qualityCandidates(preferred: String) -> [String] {
        let normalized = preferred.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let q = normalized.isEmpty ? StreamQuality.highest.apiLevel : normalized
        if let idx = qualityFallbackOrder.firstIndex(of: q) {
            return Array(qualityFallbackOrder[idx...])
        }
        var out: [String] = []
        for item in [q, "lossless", "exhigh", "standard"] where !out.contains(item) { out.append(item) }
        return out
    }

    /// 單次解析 `/api/song/enhance/player/url/v1`。
    /// 業務結果（含 301 需要登入、無版權 / 無地址）以 `NeteasePlaybackAttempt` 返回；
    /// 網路 / 響應異常向上丟擲，由呼叫方按瞬時失敗重試。
    func fetchPlayback(id: String, level: String) async throws -> NeteasePlaybackAttempt {
        // 不壓縮優先：無損以上檔位必須要求 flac 編碼，
        // 寫死 aac 會讓介面回傳有損 m4a，等於白選無損。
        let losslessLevels: Set<String> = ["lossless", "hires", "jyeffect", "sky", "jymaster"]
        let encodeType = losslessLevels.contains(level.lowercased()) ? "flac" : "aac"
        let data = try await apiGet("/api/song/enhance/player/url/v1", query: [
            "ids": "[\(id)]",
            "level": level,
            "encodeType": encodeType,
            "timestamp": "\(nowMs())"
        ])
        let code = intValue(data["code"]) ?? -1
        if code == 301 { return .requiresLogin }
        guard code == 200 else { return .failure(.unknown, requiresPurchase: false) }
        guard let obj = Self.extractPlaybackData(data) else {
            return .failure(.noPlayUrl, requiresPurchase: false)
        }
        if let url = Self.cleanPlaybackString(obj["url"]), !url.isEmpty {
            let stream = NeteasePlaybackStream(
                url: url,
                level: Self.cleanPlaybackString(obj["level"]),
                type: Self.cleanPlaybackString(obj["type"]),
                bitrateKbps: Self.playbackBitrateKbps(obj),
                sampleRateHz: Self.playbackSampleRateHz(obj),
                isPreview: Self.hasPreviewInfo(obj)
            )
            return .success(stream)
        }
        return Self.classifyPlaybackFailure(obj)
    }

    static func extractPlaybackData(_ data: [String: Any]) -> [String: Any]? {
        if let obj = data["data"] as? [String: Any] { return obj }
        if let arr = data["data"] as? [[String: Any]] { return arr.first }
        return nil
    }

    /// 只要介面明確給出 `freeTrialInfo`（非 null）就按試聽片段處理。
    static func hasPreviewInfo(_ obj: [String: Any]) -> Bool {
        guard let raw = obj["freeTrialInfo"] else { return false }
        return !(raw is NSNull)
    }

    static func classifyPlaybackFailure(_ obj: [String: Any]) -> NeteasePlaybackAttempt {
        let dataCode = intFromAny(obj["code"])
        let privilege = obj["freeTrialPrivilege"] as? [String: Any]
        let cannotListen = intFromAny(privilege?["cannotListenReason"])
        let fee = intFromAny(obj["fee"]) ?? 0
        if dataCode == 404 { return .failure(.noPermission, requiresPurchase: false) }
        if cannotListen == 1 || fee > 0 { return .failure(.noPermission, requiresPurchase: true) }
        return .failure(.noPlayUrl, requiresPurchase: false)
    }

    private static func intFromAny(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func cleanPlaybackString(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        let s: String
        if let str = value as? String { s = str } else { s = String(describing: value) }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "null" { return nil }
        return trimmed
    }

    private static func playbackBitrateKbps(_ obj: [String: Any]) -> Int? {
        for key in ["br", "bitrate", "bitrateKbps"] {
            if let raw = intFromAny(obj[key]), raw > 0 {
                let kbps = raw >= 10_000 ? raw / 1_000 : raw
                if kbps > 0 { return kbps }
            }
        }
        return nil
    }

    private static func playbackSampleRateHz(_ obj: [String: Any]) -> Int? {
        for key in ["sr", "sampleRate", "samplingRate"] {
            if let raw = intFromAny(obj[key]), raw > 0 { return raw }
        }
        return nil
    }

    /// 相容舊呼叫：解析到可用地址返回 URL，否則 nil（業務失敗不拋錯）。
    func playUrl(id: String, level: String? = nil) async throws -> String? {
        let attempt = try await fetchPlayback(id: id, level: level ?? quality.apiLevel)
        if case .success(let stream) = attempt { return stream.url }
        return nil
    }

    // MARK: - Lyrics
    /// 喜歡/取消喜歡一首歌（同步到網易雲「我喜歡的音樂」）。
    /// 對齊 upstream NeteaseClient.likeSong：weapi /radio/like，
    /// params: alg=itembased, trackId, like, time=3（+ csrf_token）。
    func setLiked(songId: String, like: Bool) async throws {
        guard isLoggedIn else { throw NeteaseError.notLoggedIn }
        let params: [String: Any] = [
            "alg": "itembased",
            "trackId": songId,
            "like": like,
            "time": "3",
            "csrf_token": csrfToken
        ]
        let (json, _) = try await weapiRaw(path: "/weapi/radio/like", params: params)
        let code = intValue(json["code"]) ?? 0
        guard code == 200 else {
            throw NeteaseError.apiError(code, message(json))
        }
    }

    func lyrics(id: String) async throws -> (lrc: String?, yrc: String?, translated: String?) {
        // 必須帶 yv=-1 才會回傳逐字 YRC（舊版沒帶，yrc 永遠是 nil）；
        // kv=-1 取卡拉 OK 歌詞欄位備用。
        let data = try await apiGet("/api/song/lyric", query: [
            "id": id, "lv": "-1", "tv": "-1", "rv": "-1", "yv": "-1", "kv": "-1"
        ])
        var result = Self.extractLyrics(data)
        if (result.lrc ?? "").isEmpty && (result.yrc ?? "").isEmpty {
            // 舊介面在部分地區 / 部分歌曲回空時，改打新版 lyric/v1 再試一次，
            // 不要一次失敗就讓歌詞頁空白。
            if let v1 = try? await apiGet("/api/song/lyric/v1", query: [
                "id": id, "cp": "false", "tv": "0", "lv": "0", "rv": "0",
                "kv": "0", "yv": "0", "ytv": "0", "yrv": "0"
            ]) {
                let fallback = Self.extractLyrics(v1)
                if !(fallback.lrc ?? "").isEmpty || !(fallback.yrc ?? "").isEmpty {
                    result = fallback
                }
            }
        }
        return result
    }

    private static func extractLyrics(_ data: [String: Any])
        -> (lrc: String?, yrc: String?, translated: String?) {
        let lrc = (data["lrc"] as? [String: Any])?["lyric"] as? String
        let yrc = (data["yrc"] as? [String: Any])?["lyric"] as? String
        let translated = (data["tlyric"] as? [String: Any])?["lyric"] as? String
        return (lrc, yrc, translated)
    }

    // MARK: - 首頁：推薦歌單
    func personalizedPlaylists(limit: Int = 12) async throws -> [Playlist] {
        let data = try await apiGet("/api/personalized/playlist", query: [
            "limit": String(limit), "timestamp": "\(nowMs())"
        ])
        guard let arr = data["result"] as? [[String: Any]] else { return [] }
        return arr.compactMap { parsePlaylist($0) }
    }

    // MARK: - 首頁：雷達歌單（私人雷達系列）
    func radarPlaylists() async -> [Playlist] {
        var result: [Playlist] = []
        for def in Self.radarDefinitions {
            if let data = try? await apiGet("/api/playlist/detail", query: ["id": String(def.id)]),
               let pl = (data["result"] as? [String: Any]) ?? (data["playlist"] as? [String: Any]),
               let parsed = parsePlaylist(pl) {
                let name = parsed.name.isEmpty ? def.name : parsed.name
                result.append(Playlist(id: def.id, name: name, coverUrl: parsed.coverUrl,
                                       playCount: nil, trackCount: parsed.trackCount,
                                       creatorName: "私人雷達", desc: parsed.desc))
            } else {
                result.append(Playlist(id: def.id, name: def.name, coverUrl: nil, playCount: nil,
                                       trackCount: nil, creatorName: "私人雷達", desc: nil))
            }
        }
        return result
    }

    // MARK: - 首頁：新歌速遞
    func newSongs() async throws -> [NeteaseSong] {
        let data = try await apiGet("/api/personalized/newsong", query: ["type": "recommend"])
        guard let arr = data["result"] as? [[String: Any]] else { return [] }
        return arr.compactMap { dict -> NeteaseSong? in
            if let song = dict["song"] as? [String: Any] {
                var s = parseSong(song)
                if s?.coverUrl == nil, let pic = dict["picUrl"] as? String { s?.coverUrl = pic }
                return s
            }
            return parseSong(dict)
        }
    }

    // MARK: - 首頁：每日推薦（需登入）
    /// 明文 `/api/v1/discovery/recommend/songs` 返回 `recommend` 陣列；
    /// 未登入時返回空陣列，登入後返回你的每日推薦。
    func dailyRecommendSongs() async throws -> [NeteaseSong] {
        guard isLoggedIn else { throw NeteaseError.notLoggedIn }
        let data = try await apiGet("/api/v1/discovery/recommend/songs", query: ["timestamp": "\(nowMs())"])
        let code = intValue(data["code"]) ?? 200
        if code != 200 {
            throw NeteaseError.apiError(code, message(data))
        }
        let arr = (data["recommend"] as? [[String: Any]])
            ?? ((data["data"] as? [String: Any])?["dailySongs"] as? [[String: Any]])
            ?? []
        return arr.compactMap { dict -> NeteaseSong? in
            if let song = dict["song"] as? [String: Any] { return parseSong(song) }
            return parseSong(dict)
        }
    }

    // MARK: - 首頁：私人漫遊 / 私人 FM（可匿名）
    /// 每次 `/api/v1/radio/get` 返回一批歌曲；多次請求合併去重，得到可直接連播的佇列。
    func personalFmSongs(maxBatches: Int = 4) async throws -> [NeteaseSong] {
        var result: [NeteaseSong] = []
        var seen = Set<Int64>()
        let batches = max(1, maxBatches)
        for i in 0..<batches {
            let data = try await apiGet("/api/v1/radio/get", query: ["timestamp": "\(nowMs())"])
            let code = intValue(data["code"]) ?? 200
            if code != 200 {
                if result.isEmpty { throw NeteaseError.apiError(code, message(data)) }
                break
            }
            let items = data["data"] as? [[String: Any]] ?? []
            var added = 0
            for dict in items {
                if let s = parseSong(dict), !seen.contains(s.id) {
                    seen.insert(s.id)
                    result.append(s)
                    added += 1
                }
            }
            if items.isEmpty || added == 0 || result.count >= 20 { break }
            if i < batches - 1 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        return result
    }

    // MARK: - 排行榜（榜單列表）
    func rankings() async throws -> [Ranking] {
        let data = try await apiGet("/api/toplist/detail", query: ["timestamp": "\(nowMs())"])
        guard let arr = data["list"] as? [[String: Any]] else { return [] }
        return arr.compactMap { dict -> Ranking? in
            guard let id = int64Value(dict["id"]) else { return nil }
            let name = dict["name"] as? String ?? ""
            let cover = dict["coverImgUrl"] as? String ?? dict["picUrl"] as? String
            let update = int64Value(dict["updateTime"])
            var top: [NeteaseSong] = []
            if let tracks = dict["tracks"] as? [[String: Any]] {
                top = tracks.prefix(5).compactMap { parseSong($0) }
            }
            return Ranking(id: id, name: name, coverUrl: cover, updateTime: update, topSongs: top)
        }
    }

    // MARK: - 探索頁：分類歌單
    func playlistList(cat: String, limit: Int = 20, offset: Int = 0) async throws -> [Playlist] {
        let data = try await apiGet("/api/playlist/list", query: [
            "cat": cat,
            "order": "hot",
            "limit": String(limit),
            "offset": String(offset),
            "total": "true",
            "timestamp": "\(nowMs())"
        ])
        let code = intValue(data["code"]) ?? 200
        guard code == 200 else { throw NeteaseError.apiError(code, message(data)) }
        guard let arr = data["playlists"] as? [[String: Any]] else { return [] }
        return arr.compactMap { parsePlaylist($0) }
    }

    // MARK: - 歌單詳情
    func playlistDetail(id: Int64) async throws -> PlaylistDetail? {
        let data = try await apiGet("/api/playlist/detail", query: ["id": String(id), "n": "1000", "s": "0"])
        // 明文介面返回頂層 result
        let pl = (data["playlist"] as? [String: Any]) ?? (data["result"] as? [String: Any])
        guard let pl else { return nil }
        let pid = int64Value(pl["id"]) ?? id
        let name = pl["name"] as? String ?? ""
        let cover = pl["coverImgUrl"] as? String ?? pl["picUrl"] as? String
        let desc = pl["description"] as? String
        let creator = (pl["creator"] as? [String: Any])?["nickname"] as? String
        let count = intValue(pl["trackCount"])

        var tracks: [NeteaseSong] = []
        if let directTracks = pl["tracks"] as? [[String: Any]], !directTracks.isEmpty {
            tracks = directTracks.compactMap { parseSong($0) }
        }
        if let trackIds = pl["trackIds"] as? [[String: Any]] {
            let ids = trackIds.compactMap { int64Value($0["id"]) }
            if ids.count > tracks.count {
                if let full = try? await songDetails(ids: Array(ids.prefix(100))), !full.isEmpty {
                    tracks = full
                }
            }
        }
        return PlaylistDetail(id: pid, name: name, coverUrl: cover, desc: desc,
                              creatorName: creator, trackCount: count, tracks: tracks)
    }

    /// 單曲詳情（連結解析用）
    func songDetail(id: Int64) async throws -> NeteaseSong? {
        let data = try await apiGet("/api/song/detail", query: ["ids": "[\(id)]"])
        guard let arr = data["songs"] as? [[String: Any]] else { return nil }
        return arr.compactMap { parseSong($0) }.first
    }

    /// 批次獲取歌曲詳情
    private func songDetails(ids: [Int64]) async throws -> [NeteaseSong] {
        let idStrings = ids.map { String($0) }.joined(separator: ",")
        let data = try await apiGet("/api/song/detail", query: ["ids": "[\(idStrings)]"])
        guard let arr = data["songs"] as? [[String: Any]] else { return [] }
        return arr.compactMap { parseSong($0) }
    }

    /// 收藏/取消收藏歌單（同步到網易雲帳號的收藏歌單）。
    /// weapi /playlist/subscribe：t=1 收藏、t=2 取消收藏。
    func subscribePlaylist(id: Int64, subscribe: Bool) async throws {
        guard isLoggedIn else { throw NeteaseError.notLoggedIn }
        let params: [String: Any] = [
            "id": String(id),
            "t": subscribe ? 1 : 2,
            "csrf_token": csrfToken
        ]
        let (json, _) = try await weapiRaw(path: "/weapi/playlist/subscribe", params: params)
        let code = intValue(json["code"]) ?? 0
        guard code == 200 else {
            throw NeteaseError.apiError(code, message(json))
        }
    }

    // MARK: - 我的歌單
    func myPlaylists() async throws -> [Playlist] {
        guard let uid else { throw NeteaseError.notLoggedIn }
        let data = try await apiGet("/api/user/playlist", query: [
            "uid": String(uid), "limit": "100", "offset": "0", "timestamp": "\(nowMs())"
        ])
        guard let arr = data["playlist"] as? [[String: Any]] else { return [] }
        return arr.compactMap { parsePlaylist($0) }
    }

    // MARK: - 我的雲端硬碟（對照 upstream getCloudSongsCancellable）
    /// 分頁取得雲端硬碟歌曲：weapi POST /weapi/v1/cloud/get（offset/limit，需登入）。
    /// weapi 回非 200（非登入失效）時再試明文 /api/v1/cloud/get，兩者皆失敗才丟錯；
    /// code 301 一律視為登入失效（NeteaseError.notLoggedIn），由 UI 引導重新登入。
    /// 解析見 NeteaseCloudParser（對照 upstream NeteaseCloudMapping）。
    func cloudSongs(offset: Int = 0, limit: Int = 200) async throws -> NeteaseCloudPage {
        guard isLoggedIn else { throw NeteaseError.notLoggedIn }
        let safeOffset = max(0, offset)
        let safeLimit = min(1000, max(1, limit))
        let params: [String: Any] = [
            "offset": String(safeOffset),
            "limit": String(safeLimit),
            "csrf_token": csrfToken
        ]
        do {
            let (json, _) = try await weapiRaw(path: "/weapi/v1/cloud/get", params: params)
            return try NeteaseCloudParser.parse(json, offset: safeOffset)
        } catch let error as NeteaseError {
            if case .notLoggedIn = error { throw error }
            // 明文端點備援（部分地區/帳號 weapi 會回非 200）
            let data = try await apiGet("/api/v1/cloud/get", query: [
                "offset": String(safeOffset),
                "limit": String(safeLimit),
                "timestamp": "\(nowMs())"
            ])
            return try NeteaseCloudParser.parse(data, offset: safeOffset)
        }
    }

    // MARK: - 帳號資訊
    func fetchAccount() async {
        guard let data = try? await apiGet("/api/w/nuser/account/get", query: [:]) else { return }
        if let account = data["account"] as? [String: Any], let id = int64Value(account["id"]), id != 0 {
            uid = id
            UserDefaults.standard.set(id, forKey: "netease_uid")
        }
        if let profile = data["profile"] as? [String: Any],
           let name = profile["nickname"] as? String, !name.isEmpty {
            nickname = name
            UserDefaults.standard.set(name, forKey: "netease_nickname")
        }
        isLoggedIn = (uid != nil)
    }

    // MARK: - 登入：傳送驗證碼
    func sendCaptcha(phone: String) async throws {
        let data = try await apiGet("/api/sms/captcha/sent", query: ["cellphone": phone, "timestamp": "\(nowMs())"])
        let code = intValue(data["code"]) ?? -1
        if code != 200 {
            throw NeteaseError.apiError(code, message(data) ?? "驗證碼傳送失敗")
        }
    }

    // MARK: - 登入：驗證碼登入（weapi 加密）
    /// 2026-12 起網易雲會以 8821 風控要求「切換登入方式」，明文介面返回 401 ENC。
    /// 這裡按原版做加密請求；若仍被風控會丟擲明確中文提示，引導改用網頁/掃描登入。
    func loginByCaptcha(phone: String, captcha: String) async throws {
        let params: [String: Any] = [
            "phone": phone,
            "captcha": captcha,
            "countrycode": "86",
            "rememberLogin": "true",
            "csrf_token": csrfToken
        ]
        let (data, response) = try await weapiRaw(path: "/weapi/login/cellphone", params: params)
        let code = intValue(data["code"]) ?? -1
        if code == 200 {
            if let c = extractCookieString(json: data, response: response), c.contains("MUSIC_U") {
                cookie = c
                let ok = await verifyLogin()
                if !ok {
                    clearCookie()
                    throw NeteaseError.apiError(-1, "登入成功但帳號校驗失敗，請重試")
                }
                return
            }
            throw NeteaseError.apiError(-1, "登入成功但未返回 Cookie，請改用網頁登入")
        }
        if [8821, 8810, -462, -460].contains(code) {
            throw NeteaseError.apiError(code, "網易雲風控要求切換登入方式，請改用「網頁登入」或「掃描登入」")
        }
        throw NeteaseError.apiError(code, message(data))
    }

    // MARK: - 登入：QR Code key
    func requestQRCodeKey() async throws -> String {
        let data = try await apiGet("/api/login/qrcode/unikey", query: ["type": "1", "timestamp": "\(nowMs())"])
        let code = intValue(data["code"]) ?? -1
        if code != 200 {
            throw NeteaseError.apiError(code, message(data) ?? "獲取QR Code失敗")
        }
        guard let key = data["unikey"] as? String, !key.isEmpty else {
            throw NeteaseError.badResponse
        }
        return key
    }

    // MARK: - 登入：QR Code輪詢
    /// 明文介面 `/api/login/qrcode/client/login`：800 過期 / 801 等待 / 802 已掃描待確認 / 803 成功
    func checkQRCode(key: String) async throws -> QRLoginResult {
        let (data, response) = try await apiGetRaw("/api/login/qrcode/client/login", query: [
            "key": key, "type": "1", "timestamp": "\(nowMs())"
        ])
        let code = intValue(data["code"]) ?? 0
        switch code {
        case 800:
            return .expired
        case 801, 802:
            return .waiting
        case 803:
            if let c = extractCookieString(json: data, response: response), c.contains("MUSIC_U") {
                return .success(cookie: c, uid: nil, nickname: nil)
            }
            return .failed("登入已確認但未取得 Cookie，請重試或改用網頁登入")
        case 8821, 8810, -462, -460:
            return .failed("網易雲限制了該QR Code（\(code)），請改用網頁登入")
        default:
            return .failed(message(data) ?? "QR Code登入失敗（\(code)）")
        }
    }

    /// 保留舊介面：掃描成功後非同步驗證
    func completeQRLogin(cookie: String) {
        applyLoginCookie(cookie)
    }

    // MARK: - Plain API transport
    private func apiGetRaw(_ path: String, query: [String: String]) async throws -> ([String: Any], HTTPURLResponse?) {
        var components = URLComponents(string: base + path)
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw NeteaseError.badResponse }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }

        let (data, response) = try await session.dataTask(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard status == 200 else { throw NeteaseError.apiError(status, nil) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NeteaseError.badResponse
        }
        return (json, http)
    }

    // internal（非 private）：NeteaseComments.swift 的 extension 共用同一傳輸層
    func apiGet(_ path: String, query: [String: String]) async throws -> [String: Any] {
        let result = try await apiGetRaw(path, query: query)
        return result.0
    }

    /// 明文 POST 表單（原版 CryptoMode.API：引數不加密、form-urlencoded），
    /// 歌手詳情 / 熱門歌曲 / 專輯列表等介面走這條。
    func apiPostForm(_ path: String, params: [String: String]) async throws -> [String: Any] {
        guard let url = URL(string: base + path) else { throw NeteaseError.badResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let body = params
            .sorted { $0.key < $1.key }
            .map { "\(percentEncode($0.key))=\(percentEncode($0.value))" }
            .joined(separator: "&")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.dataTask(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw NeteaseError.apiError(status, nil) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NeteaseError.badResponse
        }
        return json
    }

    // MARK: - weapi transport（保留給驗證碼登入）
    private func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func weapiRaw(path: String, params: [String: Any]) async throws -> ([String: Any], HTTPURLResponse?) {
        guard let encrypted = NeteaseCrypto.encrypt(params) else { throw NeteaseError.badResponse }
        guard let url = URL(string: base + path) else { throw NeteaseError.badResponse }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        let body = "params=\(percentEncode(encrypted.params))&encSecKey=\(percentEncode(encrypted.encSecKey))"
        request.httpBody = body.data(using: .utf8)
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }

        let (data, response) = try await session.dataTask(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard status == 200 else { throw NeteaseError.apiError(status, nil) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NeteaseError.badResponse
        }
        return (json, http)
    }

    // MARK: - Parsing
    private func parseSong(_ dict: [String: Any]) -> NeteaseSong? {
        guard let id = int64Value(dict["id"]) else { return nil }
        let rawName = dict["name"] as? String ?? ""
        let name = rawName.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let artists = (dict["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
            ?? (dict["ar"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        let albumDict = (dict["album"] as? [String: Any]) ?? (dict["al"] as? [String: Any])
        let album = albumDict?["name"] as? String
        let durationMs = intValue(dict["duration"]) ?? intValue(dict["dt"])
        let coverUrl = (albumDict?["picUrl"] as? String)
            ?? (dict["picUrl"] as? String)
            ?? ((dict["artists"] as? [[String: Any]])?.first?["img1v1Url"] as? String)
        return NeteaseSong(id: id, name: name, artists: artists, album: album,
                           durationMs: durationMs, coverUrl: coverUrl)
    }

    private func parsePlaylist(_ dict: [String: Any]) -> Playlist? {
        guard let id = int64Value(dict["id"]) else { return nil }
        let name = (dict["name"] as? String ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let cover = dict["picUrl"] as? String ?? dict["coverImgUrl"] as? String
        let playCount = intValue(dict["playCount"])
        let trackCount = intValue(dict["trackCount"])
        let creator = (dict["creator"] as? [String: Any])?["nickname"] as? String
            ?? dict["creatorName"] as? String
        let desc = dict["description"] as? String ?? dict["copywriter"] as? String
        return Playlist(id: id, name: name, coverUrl: cover, playCount: playCount,
                        trackCount: trackCount, creatorName: creator, desc: desc)
    }
}

// MARK: - Errors
enum NeteaseError: LocalizedError {
    case badResponse
    case apiError(Int, String?)
    case noResult
    case notLoggedIn

    var errorDescription: String? {
        switch self {
        case .badResponse: return "響應解析失敗"
        case .apiError(let code, let msg):
            if let msg, !msg.isEmpty { return "網易雲錯誤 \(code): \(msg)" }
            return "網易雲錯誤 \(code)"
        case .noResult: return "沒有找到結果"
        case .notLoggedIn: return "請先登入網易雲帳號"
        }
    }
}
