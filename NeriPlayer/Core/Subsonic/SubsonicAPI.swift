import Foundation
import Combine
import CryptoKit
import Security

// MARK: - Subsonic 自建伺服器（Navidrome / Airsonic / Gonic 等）
//
// 對照 upstream modules/platform/.../subsonic/api/SubsonicClient.kt：
// - Token auth：t = md5(password + salt)，s = 隨機 salt，每次請求重新產生；
//   密碼本身不送出網路（但帶 t/s 的 URL 等同短期憑證，絕不寫進 log、
//   不存進 Track / 歌單 / 同步 JSON / 一起聽房間狀態）。
// - 引數 v=1.16.1、c=NeriPlayer、f=json，端點 {base}/rest/{method}.view。
// - 伺服器 URL / 帳號存 UserDefaults（非機密）；密碼只存 Keychain。
//
// Track 表示法：channelId = "subsonic"，audioId = 歌曲 id，
// subAudioId = coverArt id，streamUrl / coverUrl 一律 nil，
// 播放當下由 AppCoordinator.resolveStream 向本類別即時產生帶 auth 的
// stream URL（見 resolveStream 的 subsonic 分支），封面同理由 UI 即時產生。
// 這樣佇列、我喜歡、本地歌單、同步 payload、一起聽同步都不會外洩憑證。

extension SourceRegistry {
    static let subsonicId = "subsonic"
}

struct SubsonicAlbum: Identifiable, Hashable {
    let id: String
    let name: String
    let artist: String?
    let coverArtId: String?
    let songCount: Int?
    let year: Int?
}

struct SubsonicSong: Identifiable, Hashable {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let albumId: String?
    let coverArtId: String?
    let durationSeconds: Int?
    let trackNumber: Int?
    let suffix: String?

    /// 轉成本 App 的 Track（不含任何帶 auth 的 URL，理由見檔頭）。
    var track: Track {
        var t = Track(
            stableKey: Track.makeStableKey(channelId: SourceRegistry.subsonicId, audioId: id),
            channelId: SourceRegistry.subsonicId,
            audioId: id,
            subAudioId: coverArtId,
            name: title,
            artist: artist ?? "未知歌手"
        )
        t.album = album
        t.durationMs = durationSeconds.map { $0 * 1000 }
        return t
    }
}

struct SubsonicError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func protocolError(code: Int) -> SubsonicError {
        // 對照 Subsonic API 錯誤碼；不回顯伺服器原始訊息（可能含敏感資訊）。
        switch code {
        case 0: return SubsonicError(message: "Subsonic 伺服器回報未知錯誤")
        case 10: return SubsonicError(message: "Subsonic 請求缺少必要引數")
        case 20: return SubsonicError(message: "Subsonic API 版本不相容，請更新伺服器")
        case 30: return SubsonicError(message: "Subsonic API 版本不相容，請更新 App")
        case 40: return SubsonicError(message: "Subsonic 帳號或密碼錯誤")
        case 41: return SubsonicError(message: "此帳號不支援 token 登入，請在伺服器改用一般密碼登入")
        case 50: return SubsonicError(message: "Subsonic 帳號許可權不足（伺服器拒絕此操作）")
        case 60: return SubsonicError(message: "Subsonic 試用期已過（伺服器授權問題）")
        case 70: return SubsonicError(message: "Subsonic 伺服器找不到請求的內容")
        default: return SubsonicError(message: "Subsonic 伺服器錯誤（程式碼 \(code)）")
        }
    }
}

@MainActor
final class SubsonicAPI: ObservableObject {
    static let shared = SubsonicAPI()

    private static let keychainService = "com.neri.player.subsonic"
    private static let passwordAccount = "password"

    /// 伺服器基底 URL（如 https://music.example.com 或 http://192.168.1.10:4533，
    /// 可含子路徑如 https://example.com/navidrome）。
    @Published private(set) var serverURLString: String
    @Published private(set) var username: String
    /// 是否已存密碼（密碼本身不發布、不顯示）。
    @Published private(set) var hasPassword: Bool
    /// 強制伺服器轉碼 MP3 320k（原格式為 OGG/Opus 等 iOS 不支援格式時開啟）。
    @Published var forceTranscodeMP3: Bool {
        didSet { UserDefaults.standard.set(forceTranscodeMP3, forKey: "subsonic_force_mp3") }
    }

    private let session: URLSession

    private init() {
        serverURLString = UserDefaults.standard.string(forKey: "subsonic_server_url") ?? ""
        username = UserDefaults.standard.string(forKey: "subsonic_username") ?? ""
        hasPassword = CredentialKeychain.get(service: Self.keychainService,
                                             account: Self.passwordAccount) != nil
        forceTranscodeMP3 = UserDefaults.standard.bool(forKey: "subsonic_force_mp3")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config)
    }

    var isConfigured: Bool {
        !serverURLString.isEmpty && !username.isEmpty && hasPassword
    }

    var serverHostDisplay: String {
        URL(string: serverURLString)?.host ?? serverURLString
    }

    // MARK: - 設定

    /// 儲存設定。password 為空字串時保留既有密碼（編輯 URL/帳號時不必重打）。
    /// 回傳錯誤訊息，nil 表示成功。
    func save(serverURL rawURL: String, username rawUsername: String,
              password: String) -> String? {
        var urlText = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while urlText.hasSuffix("/") { urlText.removeLast() }
        if urlText.hasSuffix("/rest") { urlText = String(urlText.dropLast("/rest".count)) }
        let user = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlText),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return "伺服器 URL 格式不正確，請填 http:// 或 https:// 開頭的完整地址"
        }
        guard !user.isEmpty else { return "請填 Subsonic 帳號" }
        if password.isEmpty && !hasPassword { return "請填 Subsonic 密碼" }
        serverURLString = urlText
        username = user
        UserDefaults.standard.set(urlText, forKey: "subsonic_server_url")
        UserDefaults.standard.set(user, forKey: "subsonic_username")
        if !password.isEmpty {
            CredentialKeychain.set(password, service: Self.keychainService,
                                   account: Self.passwordAccount)
            hasPassword = true
        }
        coverURLCache.removeAll()
        return nil
    }

    func clear() {
        serverURLString = ""
        username = ""
        hasPassword = false
        UserDefaults.standard.removeObject(forKey: "subsonic_server_url")
        UserDefaults.standard.removeObject(forKey: "subsonic_username")
        CredentialKeychain.set(nil, service: Self.keychainService,
                               account: Self.passwordAccount)
        coverURLCache.removeAll()
    }

    // MARK: - URL 產生（帶 auth，勿 log）

    private func makeURL(method: String, params: [String: String] = [:]) -> URL? {
        guard isConfigured,
              let password = CredentialKeychain.get(service: Self.keychainService,
                                                    account: Self.passwordAccount),
              var components = URLComponents(string: serverURLString) else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/rest/\(method).view"

        var saltBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        let salt = saltBytes.map { String(format: "%02x", $0) }.joined()
        let token = Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }.joined()

        var items = [
            URLQueryItem(name: "u", value: username),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "c", value: "NeriPlayer"),
            URLQueryItem(name: "f", value: "json")
        ]
        for (key, value) in params.sorted(by: { $0.key < $1.key }) {
            items.append(URLQueryItem(name: key, value: value))
        }
        components.queryItems = items
        return components.url
    }

    /// 播放串流 URL（帶 auth）。只在播放 / 投送當下產生，不儲存。
    func streamURL(songId: String) -> URL? {
        var params = ["id": songId, "estimateContentLength": "true"]
        if forceTranscodeMP3 {
            params["format"] = "mp3"
            params["maxBitRate"] = "320"
        }
        return makeURL(method: "stream", params: params)
    }

    /// 封面 URL 快取：salt 每次不同會讓 AsyncImage 因 URL 變化反覆過載，
    /// 故同一 coverArtId+size 只產生一次（改設定/移除時清空）。
    private var coverURLCache: [String: URL] = [:]

    /// 封面 URL（帶 auth）。只給 UI 即時顯示，不存進 Track。
    func coverArtURL(coverArtId: String?, size: Int = 400) -> URL? {
        guard let coverArtId, !coverArtId.isEmpty else { return nil }
        let key = "\(coverArtId)|\(size)"
        if let cached = coverURLCache[key] { return cached }
        guard let url = makeURL(method: "getCoverArt",
                                params: ["id": coverArtId, "size": String(size)]) else {
            return nil
        }
        coverURLCache[key] = url
        return url
    }

    // MARK: - API

    /// 連線測試（ping），成功回傳 "伺服器型別 版本" 描述。
    func ping() async throws -> String {
        let root = try await request(method: "ping")
        let type = root["type"] as? String
        let version = root["serverVersion"] as? String
        let apiVersion = root["version"] as? String
        var parts: [String] = []
        if let type { parts.append(type) }
        if let version { parts.append(version) }
        if let apiVersion { parts.append("API \(apiVersion)") }
        return parts.isEmpty ? "連線成功" : "連線成功（\(parts.joined(separator: " · "))）"
    }

    enum AlbumListType: String, CaseIterable, Identifiable {
        case newest, recent, frequent, alphabeticalByName, random
        var id: String { rawValue }
        var label: String {
            switch self {
            case .newest: return "最新加入"
            case .recent: return "最近播放"
            case .frequent: return "最常播放"
            case .alphabeticalByName: return "依名稱"
            case .random: return "隨機"
            }
        }
    }

    func albumList(type: AlbumListType, offset: Int = 0, size: Int = 50) async throws -> [SubsonicAlbum] {
        let root = try await request(method: "getAlbumList2", params: [
            "type": type.rawValue,
            "size": String(size),
            "offset": String(offset)
        ])
        let list = root["albumList2"] as? [String: Any]
        return Self.dictArray(list?["album"]).compactMap(Self.parseAlbum)
    }

    func album(id: String) async throws -> (album: SubsonicAlbum, songs: [SubsonicSong]) {
        let root = try await request(method: "getAlbum", params: ["id": id])
        guard let dict = root["album"] as? [String: Any],
              let album = Self.parseAlbum(dict) else {
            throw SubsonicError(message: "Subsonic 伺服器未回傳專輯內容")
        }
        let songs = Self.dictArray(dict["song"]).compactMap(Self.parseSong)
        return (album, songs)
    }

    func search(query: String) async throws -> (songs: [SubsonicSong], albums: [SubsonicAlbum]) {
        let root = try await request(method: "search3", params: [
            "query": query,
            "songCount": "50",
            "albumCount": "20",
            "artistCount": "0"
        ])
        let result = root["searchResult3"] as? [String: Any]
        let songs = Self.dictArray(result?["song"]).compactMap(Self.parseSong)
        let albums = Self.dictArray(result?["album"]).compactMap(Self.parseAlbum)
        return (songs, albums)
    }

    // MARK: - Transport

    private func request(method: String, params: [String: String] = [:]) async throws -> [String: Any] {
        guard isConfigured else {
            throw SubsonicError(message: "尚未設定 Subsonic 伺服器（設定頁「Subsonic 自建伺服器」填 URL / 帳號 / 密碼）")
        }
        guard let url = makeURL(method: method, params: params) else {
            throw SubsonicError(message: "Subsonic 伺服器 URL 無效，請到設定頁檢查")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            // 不把含 auth 引數的 URL 帶進錯誤訊息
            throw SubsonicError(message: "連不上 Subsonic 伺服器（\(serverHostDisplay)）：\(error.localizedDescription)")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw SubsonicError(message: "Subsonic 帳號或密碼錯誤（HTTP \(http.statusCode)）")
            }
            throw SubsonicError(message: "Subsonic 伺服器回應 HTTP \(http.statusCode)")
        }
        guard data.count <= 8 * 1024 * 1024,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let root = json["subsonic-response"] as? [String: Any] else {
            throw SubsonicError(message: "伺服器回應不是 Subsonic JSON，請確認 URL 指向 Navidrome / Airsonic 等 Subsonic 相容伺服器")
        }
        guard (root["status"] as? String) == "ok" else {
            let errorDict = root["error"] as? [String: Any]
            let code = Self.intValue(errorDict?["code"]) ?? -1
            throw SubsonicError.protocolError(code: code)
        }
        return root
    }

    // MARK: - Parsing helpers（寬鬆解碼：id 可能是數字或字串）

    private static func dictArray(_ value: Any?) -> [[String: Any]] {
        if let array = value as? [[String: Any]] { return array }
        if let single = value as? [String: Any] { return [single] }
        return []
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func parseAlbum(_ dict: [String: Any]) -> SubsonicAlbum? {
        guard let id = stringValue(dict["id"]),
              let name = stringValue(dict["name"]) ?? stringValue(dict["title"]) else { return nil }
        return SubsonicAlbum(
            id: id,
            name: name,
            artist: stringValue(dict["artist"]),
            coverArtId: stringValue(dict["coverArt"]),
            songCount: intValue(dict["songCount"]),
            year: intValue(dict["year"])
        )
    }

    private static func parseSong(_ dict: [String: Any]) -> SubsonicSong? {
        guard let id = stringValue(dict["id"]),
              let title = stringValue(dict["title"]) else { return nil }
        return SubsonicSong(
            id: id,
            title: title,
            artist: stringValue(dict["artist"]),
            album: stringValue(dict["album"]),
            albumId: stringValue(dict["albumId"]),
            coverArtId: stringValue(dict["coverArt"]),
            durationSeconds: intValue(dict["duration"]),
            trackNumber: intValue(dict["track"]),
            suffix: stringValue(dict["suffix"])
        )
    }
}
