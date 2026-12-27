import Foundation
import Combine
import CryptoKit
import Security
import AuthenticationServices
import UIKit

// MARK: - Spotify 連結（Web API + OAuth 2.0 PKCE）
//
// 官方限制（誠實面對，不做違規串流）：
// - Spotify Web API 不能把完整歌曲串流給第三方 App 在 App 內播放。
// - 完整播放只能控制使用者自己的 Spotify：本實作用 Web API Player
//   （PUT /v1/me/player/play 等）控制使用者已登入的 Spotify 裝置，需 Premium。
// - 30 秒 preview_url 已大規模下線、不可靠，只在 API 剛好有回傳時當「試聽」備援。
// - 想在本 App 內聽完整歌曲，請用「換源播放」：以歌名+歌手到網易雲 / B 站
//   找同一首在本機播放（見 AppCoordinator.playSpotifyViaAlternateSource）。
//
// 使用者需自行到 https://developer.spotify.com/dashboard 建立 App 取得
// Client ID，並把 Redirect URI 填為 neriplayer://spotify-callback。
// Client ID 存 UserDefaults（非機密）；access/refresh token 存 Keychain。

// MARK: - Models

struct SpotifyUserProfile: Equatable {
    let id: String
    let displayName: String
    let email: String?
    /// "premium" / "free" / "open"；Web API Player 控制需要 premium。
    /// 2026-02 Spotify 開發模式變更已移除 /me 的 product 欄位，
    /// 因此 nil 代表「等級未知」，不能當成免費帳號擋下播放控制；
    /// 是否有 Premium 改以 Player 介面的實際回應為準。
    let product: String?
    let avatarUrl: String?

    var isPremium: Bool { product == "premium" }
    /// 只有介面明確回 free/open 才算已知免費；nil（新版介面）不擋。
    var isKnownFree: Bool { product == "free" || product == "open" }
}

struct SpotifyTrackItem: Identifiable, Hashable {
    let id: String
    let name: String
    let artists: [String]
    let album: String?
    let durationMs: Int?
    let coverUrl: String?
    let uri: String
    let previewUrl: String?
    let externalUrl: String?

    var artistText: String { artists.joined(separator: " / ") }

    /// 轉成本 App 的 Track（channelId = spotify）。
    /// 注意：此 Track 本身沒有可串流的完整音源；播放請走 Web API Player
    /// 控制 Spotify，或「換源播放」到網易雲 / B 站。previewUrl 若存在只作試聽。
    var track: Track {
        Track.spotify(id: id, name: name, artist: artistText, album: album,
                      durationMs: durationMs, coverUrl: coverUrl,
                      previewUrl: previewUrl)
    }

    var openInSpotifyURL: URL? {
        if let externalUrl, let url = URL(string: externalUrl) { return url }
        return URL(string: "https://open.spotify.com/track/\(id)")
    }
}

struct SpotifyPlaylistItem: Identifiable, Hashable {
    let id: String
    let name: String
    let coverUrl: String?
    let trackCount: Int?
    let ownerName: String?
    let desc: String?
}

struct SpotifyDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let type: String
    let isActive: Bool
    let isRestricted: Bool
}

struct SpotifyRemotePlayback: Equatable {
    var isPlaying: Bool
    var trackName: String?
    var artistText: String?
    var coverUrl: String?
    var deviceName: String?
    var progressMs: Int?
    var durationMs: Int?
}

struct SpotifyError: LocalizedError {
    enum Kind {
        case notConfigured      // 還沒填 Client ID
        case notConnected       // 還沒登入 / token 失效
        case premiumRequired    // Web API Player 需要 Premium
        case noDevice           // 沒有可用的 Spotify 裝置
        case cancelled
        case api(Int, String)
        case network(String)
    }

    let kind: Kind

    /// API 錯誤的 HTTP 狀態碼（非 API 錯誤回 nil），供 UI 明確顯示。
    var httpStatus: Int? {
        if case .api(let code, _) = kind { return code }
        return nil
    }

    /// Spotify 回傳的原始 message（非 API 錯誤回 nil）。
    var apiMessage: String? {
        if case .api(_, let message) = kind { return message }
        return nil
    }

    var isForbidden: Bool { httpStatus == 403 }

    var errorDescription: String? {
        switch kind {
        case .notConfigured:
            return "尚未填 Spotify Client ID（設定頁「Spotify」區填入，並在 Spotify Developer Dashboard 把 Redirect URI 設為 \(SpotifyAPI.redirectURI)）"
        case .notConnected:
            return "尚未連結 Spotify，請先到設定頁登入"
        case .premiumRequired:
            return "用 Web API 控制 Spotify 播放需要 Spotify Premium；免費帳號請用「在 Spotify 開啟」或「換源播放」在本 App 內聽"
        case .noDevice:
            return "找不到可用的 Spotify 裝置：請先在手機或電腦開啟 Spotify App 並隨意播一首歌，再回來點播放；或用「在 Spotify 開啟」/「換源播放」"
        case .cancelled:
            return "已取消 Spotify 登入"
        case .api(let code, let message):
            return "Spotify API 錯誤（\(code)）：\(message)"
        case .network(let message):
            return "Spotify 連線失敗：\(message)"
        }
    }
}

// MARK: - Keychain

private enum SpotifyKeychain {
    private static let service = "com.neri.player.spotify"

    static func set(_ value: String?, for key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - ASWebAuthenticationSession presentation anchor

private final class SpotifyAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let window = scene.windows.first(where: { $0.isKeyWindow }) { return window }
        }
        return scenes.first?.windows.first ?? ASPresentationAnchor()
    }
}

// MARK: - SpotifyAPI

@MainActor
final class SpotifyAPI: ObservableObject {
    static let shared = SpotifyAPI()

    /// OAuth Redirect URI；使用者在 Spotify Developer Dashboard 建立 App 時要原樣填這個值。
    static let redirectURI = "neriplayer://spotify-callback"
    static let callbackScheme = "neriplayer"

    /// 收藏同步需要的寫入許可權；舊授權缺這些 scope 時 API 會回 403。
    static let libraryModifyScope = "user-library-modify"
    static let playlistModifyScopes = ["playlist-modify-public", "playlist-modify-private"]
    static let requiredModifyScopes = [libraryModifyScope] + playlistModifyScopes

    private static let grantedScopesDefaultsKey = "spotify_granted_scopes"

    private static let scopes = [
        "user-read-private",
        "user-read-email",
        "playlist-read-private",
        "playlist-read-collaborative",
        "playlist-modify-public",
        "playlist-modify-private",
        "user-library-read",
        "user-library-modify",
        "user-read-playback-state",
        "user-modify-playback-state",
        "user-read-currently-playing"
    ].joined(separator: " ")

    /// Client ID（非機密，存 UserDefaults）。
    @Published var clientId: String {
        didSet {
            UserDefaults.standard.set(clientId, forKey: "spotify_client_id")
        }
    }
    @Published private(set) var isConnected = false
    @Published private(set) var profile: SpotifyUserProfile?
    @Published private(set) var remotePlayback: SpotifyRemotePlayback?
    @Published private(set) var isAuthorizing = false
    /// 最近一次 token 回應實際授予的 scope（存 UserDefaults）。
    /// 舊版本登入的使用者此值為空，視為授權範圍未知/可能不足。
    @Published private(set) var grantedScopes: Set<String> = []

    /// 缺少的收藏同步寫入許可權（授權範圍未知時回傳全部三個）。
    var missingModifyScopes: [String] {
        Self.requiredModifyScopes.filter { !grantedScopes.contains($0) }
    }

    var hasCompleteModifyScopes: Bool { missingModifyScopes.isEmpty }

    private let session = URLSession.shared
    private let presenter = SpotifyAuthPresenter()
    private var authSession: ASWebAuthenticationSession?
    private var accessToken: String?
    private var accessTokenExpiry: Date?

    private init() {
        clientId = UserDefaults.standard.string(forKey: "spotify_client_id") ?? ""
        accessToken = SpotifyKeychain.get("access_token")
        if let raw = SpotifyKeychain.get("access_token_expiry"),
           let ts = TimeInterval(raw) {
            accessTokenExpiry = Date(timeIntervalSince1970: ts)
        }
        isConnected = SpotifyKeychain.get("refresh_token") != nil || accessToken != nil
        if let raw = UserDefaults.standard.string(forKey: Self.grantedScopesDefaultsKey) {
            grantedScopes = Set(raw.split(separator: " ").map(String.init))
        }
    }

    var hasClientId: Bool {
        !clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - OAuth PKCE

    /// 開啟 Spotify 授權頁（ASWebAuthenticationSession + PKCE S256）。
    func connect() async throws {
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else { throw SpotifyError(kind: .notConfigured) }
        guard !isAuthorizing else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }

        let verifier = Self.makeCodeVerifier()
        let challenge = Self.codeChallenge(for: verifier)
        let state = Self.randomURLSafeString(byteCount: 16)

        var components = URLComponents(string: "https://accounts.spotify.com/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: cid),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "state", value: state),
            // 重新授權時強制顯示同意頁，確保新增的寫入 scope 被授予，
            // 而不是沿用舊授權直接跳回。
            URLQueryItem(name: "show_dialog", value: "true")
        ]
        guard let authURL = components.url else {
            throw SpotifyError(kind: .network("授權網址組裝失敗"))
        }

        let callbackURL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let authSession = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: Self.callbackScheme
            ) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else if let error = error as? ASWebAuthenticationSessionError,
                          error.code == .canceledLogin {
                    continuation.resume(throwing: SpotifyError(kind: .cancelled))
                } else {
                    continuation.resume(throwing: SpotifyError(
                        kind: .network(error?.localizedDescription ?? "授權失敗")))
                }
            }
            authSession.presentationContextProvider = presenter
            authSession.prefersEphemeralWebBrowserSession = false
            self.authSession = authSession
            if !authSession.start() {
                continuation.resume(throwing: SpotifyError(kind: .network("無法開啟 Spotify 授權頁")))
            }
        }
        authSession = nil

        let query = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { query.first(where: { $0.name == name })?.value }
        if let error = param("error") {
            throw SpotifyError(kind: .api(400, "授權被拒：\(error)"))
        }
        guard param("state") == state else {
            throw SpotifyError(kind: .api(400, "授權 state 不符，已中止（防 CSRF）"))
        }
        guard let code = param("code"), !code.isEmpty else {
            throw SpotifyError(kind: .api(400, "授權回呼沒有 code"))
        }
        try await exchangeCode(code, verifier: verifier, clientId: cid)
        isConnected = true
        try await refreshProfile()
    }

    func disconnect() {
        accessToken = nil
        accessTokenExpiry = nil
        SpotifyKeychain.set(nil, for: "access_token")
        SpotifyKeychain.set(nil, for: "refresh_token")
        SpotifyKeychain.set(nil, for: "access_token_expiry")
        profile = nil
        remotePlayback = nil
        isConnected = false
        grantedScopes = []
        UserDefaults.standard.removeObject(forKey: Self.grantedScopesDefaultsKey)
    }

    /// 一鍵重新授權：登出舊 token 後重新登入（保留 Client ID），
    /// 用於舊授權缺少 user-library-modify / playlist-modify-* scope 時。
    func reauthorize() async throws {
        disconnect()
        try await connect()
    }

    private func exchangeCode(_ code: String, verifier: String, clientId cid: String) async throws {
        let json = try await tokenRequest(form: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": cid,
            "code_verifier": verifier
        ])
        storeTokens(from: json)
    }

    private func refreshAccessToken() async throws {
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else { throw SpotifyError(kind: .notConfigured) }
        guard let refresh = SpotifyKeychain.get("refresh_token"), !refresh.isEmpty else {
            isConnected = false
            throw SpotifyError(kind: .notConnected)
        }
        let json = try await tokenRequest(form: [
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": cid
        ])
        storeTokens(from: json)
        isConnected = true
    }

    private func storeTokens(from json: [String: Any]) {
        if let token = json["access_token"] as? String {
            accessToken = token
            SpotifyKeychain.set(token, for: "access_token")
        }
        // Spotify 可能輪換 refresh_token，有回傳就更新
        if let refresh = json["refresh_token"] as? String, !refresh.isEmpty {
            SpotifyKeychain.set(refresh, for: "refresh_token")
        }
        if let scope = json["scope"] as? String, !scope.isEmpty {
            grantedScopes = Set(scope.split(separator: " ").map(String.init))
            UserDefaults.standard.set(scope, forKey: Self.grantedScopesDefaultsKey)
        }
        if let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue {
            let expiry = Date().addingTimeInterval(expiresIn)
            accessTokenExpiry = expiry
            SpotifyKeychain.set(String(expiry.timeIntervalSince1970), for: "access_token_expiry")
        }
    }

    private func tokenRequest(form: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form
            .map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, response) = try await perform(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200 else {
            let desc = (json["error_description"] as? String) ?? (json["error"] as? String) ?? "token 交換失敗"
            throw SpotifyError(kind: .api(status, desc))
        }
        return json
    }

    private func validAccessToken() async throws -> String {
        if let token = accessToken, !token.isEmpty,
           let expiry = accessTokenExpiry, expiry.timeIntervalSinceNow > 60 {
            return token
        }
        try await refreshAccessToken()
        guard let token = accessToken, !token.isEmpty else {
            throw SpotifyError(kind: .notConnected)
        }
        return token
    }

    // MARK: - Web API request helper

    /// 回傳 (JSON 物件, HTTP 狀態碼)。204 等無內容回應回傳空物件。
    @discardableResult
    private func apiRequest(method: String = "GET",
                            path: String,
                            query: [URLQueryItem] = [],
                            body: [String: Any]? = nil,
                            retryOn401: Bool = true) async throws -> ([String: Any], Int) {
        let token = try await validAccessToken()
        var components = URLComponents(string: "https://api.spotify.com/v1" + path)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw SpotifyError(kind: .network("API 網址組裝失敗"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await perform(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if status == 401 && retryOn401 {
            accessToken = nil
            accessTokenExpiry = nil
            return try await apiRequest(method: method, path: path, query: query,
                                        body: body, retryOn401: false)
        }
        if status == 204 || data.isEmpty {
            if (200..<300).contains(status) { return ([:], status) }
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            let errorObj = json["error"] as? [String: Any]
            let message = (errorObj?["message"] as? String) ?? "未知錯誤"
            let reason = (errorObj?["reason"] as? String) ?? ""
            if status == 403 && (reason == "PREMIUM_REQUIRED" || message.localizedCaseInsensitiveContains("premium")) {
                throw SpotifyError(kind: .premiumRequired)
            }
            if status == 404 && (reason == "NO_ACTIVE_DEVICE" || message.localizedCaseInsensitiveContains("device")) {
                throw SpotifyError(kind: .noDevice)
            }
            if status == 403 {
                // 保留 Spotify 原始 message，讓 UI 能分辨是許可權不足、
                // 開發模式限制還是其他原因，不要用模糊提示蓋掉。
                throw SpotifyError(kind: .api(status, message))
            }
            if status == 401 {
                isConnected = false
                throw SpotifyError(kind: .notConnected)
            }
            throw SpotifyError(kind: .api(status, message))
        }
        return (json, status)
    }

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is CancellationError {
            throw SpotifyError(kind: .cancelled)
        } catch {
            throw SpotifyError(kind: .network(error.localizedDescription))
        }
    }

    // MARK: - Profile / library

    func refreshProfile() async throws {
        let (json, _) = try await apiRequest(path: "/me")
        profile = SpotifyUserProfile(
            id: json["id"] as? String ?? "",
            displayName: (json["display_name"] as? String) ?? (json["id"] as? String) ?? "Spotify 使用者",
            email: json["email"] as? String,
            product: json["product"] as? String,
            avatarUrl: ((json["images"] as? [[String: Any]])?.first?["url"] as? String)
        )
        isConnected = true
    }

    func searchTracks(keyword: String, limit: Int = 10) async throws -> [SpotifyTrackItem] {
        let (json, _) = try await apiRequest(path: "/search", query: [
            URLQueryItem(name: "q", value: keyword),
            URLQueryItem(name: "type", value: "track"),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 10)))
        ])
        let items = ((json["tracks"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
        return items.compactMap { Self.parseTrack($0) }
    }

    func myPlaylists() async throws -> [SpotifyPlaylistItem] {
        var result: [SpotifyPlaylistItem] = []
        var offset = 0
        while true {  // 分頁抓完為止，無上限
            let (json, _) = try await apiRequest(path: "/me/playlists", query: [
                URLQueryItem(name: "limit", value: "50"),
                URLQueryItem(name: "offset", value: String(offset))
            ])
            let items = (json["items"] as? [[String: Any]]) ?? []
            result += items.compactMap { Self.parsePlaylist($0) }
            if json["next"] is NSNull || json["next"] == nil || items.isEmpty { break }
            offset += items.count
        }
        return result
    }

    func playlistTracks(playlistId: String) async throws -> [SpotifyTrackItem] {
        // 2026-02 Spotify 開發模式變更：歌單曲目介面由 /playlists/{id}/tracks
        // 改名為 /playlists/{id}/items，舊路徑會回 403；且多數列表介面 limit
        // 上限降為 50（舊值 100 會回 400 Invalid limit，同搜尋 limit 的坑）。
        // 先打新介面，失敗再退回舊介面；回傳專案同時相容 track / item 兩種欄位名。
        do {
            return try await playlistTracksPage(playlistId: playlistId, endpoint: "items")
        } catch let error as SpotifyError {
            if case .cancelled = error.kind { throw error }
            return try await playlistTracksPage(playlistId: playlistId, endpoint: "tracks")
        }
    }

    private func playlistTracksPage(playlistId: String, endpoint: String) async throws -> [SpotifyTrackItem] {
        var result: [SpotifyTrackItem] = []
        var offset = 0
        while true {  // 每頁 50 首，分頁抓完為止，無上限
            let (json, _) = try await apiRequest(path: "/playlists/\(playlistId)/\(endpoint)", query: [
                URLQueryItem(name: "limit", value: "50"),
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "additional_types", value: "track")
            ])
            let items = (json["items"] as? [[String: Any]]) ?? []
            for item in items {
                // 歌單專案可能是 null（已下架）或 episode，parseTrack 會擋掉；
                // 新介面欄位名可能是 item，舊介面是 track，兩者都試。
                let trackObj = (item["track"] as? [String: Any]) ?? (item["item"] as? [String: Any])
                if let trackObj, let parsed = Self.parseTrack(trackObj) {
                    result.append(parsed)
                }
            }
            if json["next"] is NSNull || json["next"] == nil || items.isEmpty { break }
            offset += items.count
        }
        return result
    }

    func savedTracks() async throws -> [SpotifyTrackItem] {
        var result: [SpotifyTrackItem] = []
        var offset = 0
        while true {  // 分頁抓完為止，無上限
            let (json, _) = try await apiRequest(path: "/me/tracks", query: [
                URLQueryItem(name: "limit", value: "50"),
                URLQueryItem(name: "offset", value: String(offset))
            ])
            let items = (json["items"] as? [[String: Any]]) ?? []
            for item in items {
                if let trackObj = item["track"] as? [String: Any],
                   let parsed = Self.parseTrack(trackObj) {
                    result.append(parsed)
                }
            }
            if json["next"] is NSNull || json["next"] == nil || items.isEmpty { break }
            offset += items.count
        }
        return result
    }

    /// 加入/移出 Spotify「已按讚的歌曲」（PUT/DELETE /me/tracks）。
    /// 需要 user-library-modify scope；舊授權沒有此 scope 時會回 403，
    /// 使用者需在設定頁登出後重新登入授權。
    func setSavedTrack(id: String, saved: Bool) async throws {
        // 2026-02 Spotify 開發模式變更：PUT/DELETE /me/tracks 已移除（回 403），
        // 改用統一 library 介面，uris 以 Spotify URI 格式傳入。
        try await apiRequest(method: saved ? "PUT" : "DELETE",
                             path: "/me/library",
                             query: [URLQueryItem(name: "uris", value: "spotify:track:\(id)")])
    }

    /// 收藏/取消收藏 Spotify 歌單（PUT/DELETE /playlists/{id}/followers）。
    /// 需要 playlist-modify-public/private scope；舊授權沒有時回 403，
    /// 使用者需登出後重新登入授權。
    func setPlaylistFollowed(id: String, followed: Bool) async throws {
        // 2026-02 變更：PUT/DELETE /playlists/{id}/followers 已移除，改用 /me/library。
        try await apiRequest(method: followed ? "PUT" : "DELETE",
                             path: "/me/library",
                             query: [URLQueryItem(name: "uris", value: "spotify:playlist:\(id)")])
    }

    // MARK: - Web API Player（控制使用者 Spotify 裝置，需 Premium）

    func availableDevices() async throws -> [SpotifyDevice] {
        let (json, _) = try await apiRequest(path: "/me/player/devices")
        let items = (json["devices"] as? [[String: Any]]) ?? []
        return items.compactMap { obj in
            guard let id = obj["id"] as? String, !id.isEmpty else { return nil }
            return SpotifyDevice(
                id: id,
                name: obj["name"] as? String ?? "Spotify 裝置",
                type: obj["type"] as? String ?? "",
                isActive: (obj["is_active"] as? NSNumber)?.boolValue ?? false,
                isRestricted: (obj["is_restricted"] as? NSNumber)?.boolValue ?? false
            )
        }
    }

    /// 選一台可用裝置（優先目前啟用中的）。
    private func usableDevice() async throws -> SpotifyDevice {
        if let profile, profile.isKnownFree {
            throw SpotifyError(kind: .premiumRequired)
        }
        let devices = try await availableDevices()
        let usable = devices.filter { !$0.isRestricted }
        guard let device = usable.first(where: { $0.isActive }) ?? usable.first else {
            throw SpotifyError(kind: .noDevice)
        }
        return device
    }

    /// 明確關閉 Spotify 隨機播放。舊版從不設定 shuffle，使用者 Spotify
    /// App 裡開著隨機時，從本 App 點歌就會變成隨機順序。
    private func disableShuffle(deviceId: String) async throws {
        try await apiRequest(method: "PUT", path: "/me/player/shuffle",
                             query: [URLQueryItem(name: "state", value: "false"),
                                     URLQueryItem(name: "device_id", value: deviceId)])
    }

    /// 在使用者的 Spotify 裝置上播放指定歌曲（完整歌曲由 Spotify App 播，不是本 App 串流）。
    func playOnSpotify(track: SpotifyTrackItem) async throws {
        let device = try await usableDevice()
        try await disableShuffle(deviceId: device.id)
        try await apiRequest(method: "PUT", path: "/me/player/play",
                             query: [URLQueryItem(name: "device_id", value: device.id)],
                             body: ["uris": [track.uri]])
        markRemotePlaying(track: track, device: device)
    }

    /// 照清單順序播放：歌單傳 context_uri + offset（Spotify 端照歌單
    /// 順序續播），收藏/搜尋清單傳照顯示順序的 uris + offset。
    /// 播放前明確關閉隨機，確保下一首就是清單下一首。
    func playOnSpotify(items: [SpotifyTrackItem], startAt index: Int,
                       contextUri: String? = nil) async throws {
        guard !items.isEmpty else { return }
        let start = min(max(0, index), items.count - 1)
        let device = try await usableDevice()
        try await disableShuffle(deviceId: device.id)
        let body: [String: Any]
        if let contextUri, !contextUri.isEmpty {
            body = ["context_uri": contextUri,
                    "offset": ["position": start]]
        } else {
            // uris 一次最多送 100 首（Spotify 限制），從點選那首往後送，
            // offset 0 即點選曲目，之後照清單順序。
            let slice = Array(items[start..<min(items.count, start + 100)])
            body = ["uris": slice.map(\.uri),
                    "offset": ["position": 0]]
        }
        try await apiRequest(method: "PUT", path: "/me/player/play",
                             query: [URLQueryItem(name: "device_id", value: device.id)],
                             body: body)
        markRemotePlaying(track: items[start], device: device)
    }

    private func markRemotePlaying(track: SpotifyTrackItem, device: SpotifyDevice) {
        remotePlayback = SpotifyRemotePlayback(
            isPlaying: true,
            trackName: track.name,
            artistText: track.artistText,
            coverUrl: track.coverUrl,
            deviceName: device.name,
            progressMs: 0,
            durationMs: track.durationMs
        )
        // 稍等 Spotify 端切換完成再同步一次真實狀態
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await self?.refreshRemotePlayback()
        }
    }

    func pauseSpotify() async throws {
        try await apiRequest(method: "PUT", path: "/me/player/pause")
        remotePlayback?.isPlaying = false
    }

    func resumeSpotify() async throws {
        try await apiRequest(method: "PUT", path: "/me/player/play")
        remotePlayback?.isPlaying = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await self?.refreshRemotePlayback()
        }
    }

    func nextOnSpotify() async throws {
        try await apiRequest(method: "POST", path: "/me/player/next")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await self?.refreshRemotePlayback()
        }
    }

    func previousOnSpotify() async throws {
        try await apiRequest(method: "POST", path: "/me/player/previous")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await self?.refreshRemotePlayback()
        }
    }

    /// 同步 Spotify 目前播放狀態（無裝置在播時 remotePlayback = nil）。
    func refreshRemotePlayback() async {
        guard isConnected else { return }
        do {
            let (json, status) = try await apiRequest(path: "/me/player")
            if status == 204 || json.isEmpty {
                remotePlayback = nil
                return
            }
            let item = json["item"] as? [String: Any]
            let device = json["device"] as? [String: Any]
            remotePlayback = SpotifyRemotePlayback(
                isPlaying: (json["is_playing"] as? NSNumber)?.boolValue ?? false,
                trackName: item?["name"] as? String,
                artistText: ((item?["artists"] as? [[String: Any]]) ?? [])
                    .compactMap { $0["name"] as? String }
                    .joined(separator: " / "),
                coverUrl: (((item?["album"] as? [String: Any])?["images"] as? [[String: Any]])?.first?["url"] as? String),
                deviceName: device?["name"] as? String,
                progressMs: (json["progress_ms"] as? NSNumber)?.intValue,
                durationMs: (item?["duration_ms"] as? NSNumber)?.intValue
            )
        } catch {
            // 狀態同步失敗不打擾使用者，保留上次已知狀態
        }
    }

    // MARK: - Parsing

    nonisolated static func parseTrack(_ obj: [String: Any]) -> SpotifyTrackItem? {
        // episode / 本地檔案 / 已下架曲目 id 可能為 null，直接略過
        guard let id = obj["id"] as? String, !id.isEmpty else { return nil }
        if let type = obj["type"] as? String, type != "track" { return nil }
        let album = obj["album"] as? [String: Any]
        let images = (album?["images"] as? [[String: Any]]) ?? []
        return SpotifyTrackItem(
            id: id,
            name: obj["name"] as? String ?? "未知歌曲",
            artists: ((obj["artists"] as? [[String: Any]]) ?? [])
                .compactMap { $0["name"] as? String },
            album: album?["name"] as? String,
            durationMs: (obj["duration_ms"] as? NSNumber)?.intValue,
            coverUrl: images.first?["url"] as? String,
            uri: (obj["uri"] as? String) ?? "spotify:track:\(id)",
            previewUrl: obj["preview_url"] as? String,
            externalUrl: (obj["external_urls"] as? [String: Any])?["spotify"] as? String
        )
    }

    nonisolated static func parsePlaylist(_ obj: [String: Any]) -> SpotifyPlaylistItem? {
        guard let id = obj["id"] as? String, !id.isEmpty else { return nil }
        return SpotifyPlaylistItem(
            id: id,
            name: obj["name"] as? String ?? "未命名歌單",
            coverUrl: ((obj["images"] as? [[String: Any]])?.first?["url"] as? String),
            // 2026-02 變更：歌單 tracks 欄位改名 items，兩者都試。
            trackCount: (((obj["items"] as? [String: Any])?["total"] as? NSNumber)
                         ?? ((obj["tracks"] as? [String: Any])?["total"] as? NSNumber))?.intValue,
            ownerName: (obj["owner"] as? [String: Any])?["display_name"] as? String,
            desc: obj["description"] as? String
        )
    }

    // MARK: - PKCE helpers

    nonisolated static func makeCodeVerifier() -> String {
        randomURLSafeString(byteCount: 64)  // base64url 後約 86 字元，符合 RFC 7636 的 43–128
    }

    nonisolated static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    nonisolated static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
