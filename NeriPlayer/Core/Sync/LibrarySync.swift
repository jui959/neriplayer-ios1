import Foundation
import Combine

// MARK: - GitHub / WebDAV 同步（使用者自己的儲存空間）
//
// 同步內容：本地歌單 / 我喜歡 / 收藏歌單 / 部分設定，包成一份 JSON：
// - GitHub：Contents API 讀寫使用者 repo 內的一個檔案（使用者填 owner/repo + token）。
// - WebDAV：PUT/GET 使用者填的檔案 URL（帳密 Basic auth）。
// 憑證（GitHub token、WebDAV 密碼）只存 Keychain；repo / URL / 帳號存 UserDefaults。
// 手動上傳 / 下載，覆蓋前由 UI 先確認（衝突以使用者選擇為準，不做自動合併）。
// Payload 不含任何串流 URL / 帶 auth 的封面 URL / 本地檔案路徑，避免憑證外洩到 repo。

struct LibrarySyncPayload: Codable {
    struct Settings: Codable {
        var activeSource: String?
        var autoBiliSourceEnabled: Bool?
        var autoLocalSourceEnabled: Bool?
        var neteaseQuality: String?
        var duckOnCallEnabled: Bool?
        var nickname: String?
        var playbackRate: Double?
    }

    var schemaVersion: Int
    var exportedAtMs: Int64
    var likedTracks: [Track]
    var favoritePlaylists: [FavoritePlaylist]
    var localPlaylists: [LocalPlaylist]
    var settings: Settings

    var summaryText: String {
        "我喜歡 \(likedTracks.count) 首 · 本地歌單 \(localPlaylists.count) 個 · 收藏歌單 \(favoritePlaylists.count) 個"
    }
}

struct LibrarySyncError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class LibrarySyncService: ObservableObject {
    static let shared = LibrarySyncService()

    enum Backend: String, CaseIterable, Identifiable {
        case github, webdav
        var id: String { rawValue }
        var label: String { self == .github ? "GitHub" : "WebDAV" }
    }

    private static let githubKeychainService = "com.neri.player.sync.github"
    private static let webdavKeychainService = "com.neri.player.sync.webdav"

    @Published var backend: Backend {
        didSet { UserDefaults.standard.set(backend.rawValue, forKey: "sync_backend") }
    }
    // GitHub（非機密部分）
    @Published var githubOwner: String {
        didSet { UserDefaults.standard.set(githubOwner, forKey: "sync_github_owner") }
    }
    @Published var githubRepo: String {
        didSet { UserDefaults.standard.set(githubRepo, forKey: "sync_github_repo") }
    }
    @Published var githubBranch: String {
        didSet { UserDefaults.standard.set(githubBranch, forKey: "sync_github_branch") }
    }
    @Published var githubPath: String {
        didSet { UserDefaults.standard.set(githubPath, forKey: "sync_github_path") }
    }
    @Published private(set) var hasGithubToken: Bool
    // WebDAV（非機密部分）
    @Published var webdavURLString: String {
        didSet { UserDefaults.standard.set(webdavURLString, forKey: "sync_webdav_url") }
    }
    @Published var webdavUsername: String {
        didSet { UserDefaults.standard.set(webdavUsername, forKey: "sync_webdav_username") }
    }
    @Published private(set) var hasWebdavPassword: Bool

    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var lastSyncDirection: String?
    @Published private(set) var isBusy = false

    private let session: URLSession

    private init() {
        let defaults = UserDefaults.standard
        backend = Backend(rawValue: defaults.string(forKey: "sync_backend") ?? "") ?? .github
        githubOwner = defaults.string(forKey: "sync_github_owner") ?? ""
        githubRepo = defaults.string(forKey: "sync_github_repo") ?? ""
        githubBranch = defaults.string(forKey: "sync_github_branch") ?? "main"
        githubPath = defaults.string(forKey: "sync_github_path") ?? "neriplayer-sync.json"
        webdavURLString = defaults.string(forKey: "sync_webdav_url") ?? ""
        webdavUsername = defaults.string(forKey: "sync_webdav_username") ?? ""
        hasGithubToken = CredentialKeychain.get(service: Self.githubKeychainService,
                                                account: "token") != nil
        hasWebdavPassword = CredentialKeychain.get(service: Self.webdavKeychainService,
                                                   account: "password") != nil
        if let ts = defaults.object(forKey: "sync_last_at") as? Double, ts > 0 {
            lastSyncAt = Date(timeIntervalSince1970: ts)
        }
        lastSyncDirection = defaults.string(forKey: "sync_last_direction")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    // MARK: - 憑證設定

    func setGithubToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        CredentialKeychain.set(trimmed.isEmpty ? nil : trimmed,
                               service: Self.githubKeychainService, account: "token")
        hasGithubToken = !trimmed.isEmpty
    }

    func setWebdavPassword(_ password: String) {
        CredentialKeychain.set(password.isEmpty ? nil : password,
                               service: Self.webdavKeychainService, account: "password")
        hasWebdavPassword = !password.isEmpty
    }

    var isConfigured: Bool {
        switch backend {
        case .github:
            return !githubOwner.trimmingCharacters(in: .whitespaces).isEmpty
                && !githubRepo.trimmingCharacters(in: .whitespaces).isEmpty
                && hasGithubToken
        case .webdav:
            return URL(string: webdavURLString.trimmingCharacters(in: .whitespaces))?.host != nil
                && !webdavUsername.isEmpty && hasWebdavPassword
        }
    }

    // MARK: - Payload 組裝 / 套用

    /// 去掉串流 URL、帶 auth 的封面、本地檔案路徑後才進 payload。
    private static func sanitized(_ track: Track) -> Track {
        var t = track
        t.streamUrl = nil
        t.streamUrls = nil
        if t.channelId == SourceRegistry.localId { t.mediaUri = nil }
        if let cover = t.coverUrl, cover.contains("/rest/getCoverArt") {
            t.coverUrl = nil
        }
        return t
    }

    func makePayload(app: AppCoordinator) -> LibrarySyncPayload {
        LibrarySyncPayload(
            schemaVersion: 1,
            exportedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            likedTracks: app.likedTracks.map(Self.sanitized),
            favoritePlaylists: app.favoritePlaylists,
            localPlaylists: app.localPlaylists.map { playlist in
                var copy = playlist
                copy.tracks = playlist.tracks.map(Self.sanitized)
                return copy
            },
            settings: LibrarySyncPayload.Settings(
                activeSource: app.activeSource,
                autoBiliSourceEnabled: app.autoBiliSourceEnabled,
                autoLocalSourceEnabled: app.autoLocalSourceEnabled,
                neteaseQuality: app.netease.quality.rawValue,
                duckOnCallEnabled: app.engine.duckOnCallEnabled,
                nickname: UserDefaults.standard.string(forKey: "ltw_nickname"),
                playbackRate: app.playbackRate
            )
        )
    }

    /// 下載覆蓋：整批取代本機歌單與設定並持久化（UI 已先向使用者確認）。
    func apply(payload: LibrarySyncPayload, app: AppCoordinator) throws {
        guard payload.schemaVersion <= 1 else {
            throw LibrarySyncError(message: "同步檔案版本（\(payload.schemaVersion)）比目前 App 新，請先更新 App 再下載")
        }
        app.likedTracks = payload.likedTracks.map(Self.sanitized)
        app.favoritePlaylists = payload.favoritePlaylists
        app.localPlaylists = payload.localPlaylists.map { playlist in
            var copy = playlist
            copy.tracks = playlist.tracks.map(Self.sanitized)
            return copy
        }
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(app.likedTracks) {
            defaults.set(data, forKey: "liked_tracks")
        }
        if let data = try? JSONEncoder().encode(app.favoritePlaylists) {
            defaults.set(data, forKey: "favorite_playlists")
        }
        if let data = try? JSONEncoder().encode(app.localPlaylists) {
            defaults.set(data, forKey: "local_playlists")
        }
        let s = payload.settings
        if let source = s.activeSource, !source.isEmpty { app.activeSource = source }
        if let v = s.autoBiliSourceEnabled { app.autoBiliSourceEnabled = v }
        if let v = s.autoLocalSourceEnabled { app.autoLocalSourceEnabled = v }
        if let raw = s.neteaseQuality, let quality = StreamQuality(rawValue: raw) {
            app.netease.quality = quality
        }
        if let v = s.duckOnCallEnabled { app.engine.duckOnCallEnabled = v }
        if let nickname = s.nickname, !nickname.isEmpty {
            defaults.set(nickname, forKey: "ltw_nickname")
            try? app.ltw.updateNickname(nickname)
        }
        // 一起聽房間內倍速固定 1.0，房間內不套用遠端倍速
        if let rate = s.playbackRate, !app.ltw.isInRoom {
            app.setPlaybackRate(rate)
        }
    }

    // MARK: - 上傳 / 下載

    /// 上傳覆蓋遠端檔案。回傳摘要文字。
    func upload(app: AppCoordinator) async throws -> String {
        guard !isBusy else { throw LibrarySyncError(message: "同步進行中，請稍候") }
        isBusy = true
        defer { isBusy = false }
        let payload = makePayload(app: app)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        switch backend {
        case .github: try await githubUpload(data: data)
        case .webdav: try await webdavUpload(data: data)
        }
        recordSync(direction: "上傳")
        return "已上傳到 \(backend.label)：\(payload.summaryText)"
    }

    /// 下載遠端檔案並覆蓋本機。回傳摘要文字。
    func download(app: AppCoordinator) async throws -> String {
        guard !isBusy else { throw LibrarySyncError(message: "同步進行中，請稍候") }
        isBusy = true
        defer { isBusy = false }
        let data: Data
        switch backend {
        case .github: data = try await githubDownload()
        case .webdav: data = try await webdavDownload()
        }
        let payload: LibrarySyncPayload
        do {
            payload = try JSONDecoder().decode(LibrarySyncPayload.self, from: data)
        } catch {
            throw LibrarySyncError(message: "遠端檔案不是有效的 NeriPlayer 同步 JSON，未覆蓋本機資料")
        }
        try apply(payload: payload, app: app)
        recordSync(direction: "下載")
        return "已從 \(backend.label) 下載並覆蓋本機：\(payload.summaryText)"
    }

    private func recordSync(direction: String) {
        lastSyncAt = Date()
        lastSyncDirection = direction
        UserDefaults.standard.set(lastSyncAt?.timeIntervalSince1970 ?? 0, forKey: "sync_last_at")
        UserDefaults.standard.set(direction, forKey: "sync_last_direction")
    }

    // MARK: - GitHub Contents API

    private func githubContentsURL() throws -> URL {
        let owner = githubOwner.trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = githubRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = githubPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !owner.isEmpty, !repo.isEmpty, !path.isEmpty else {
            throw LibrarySyncError(message: "請先填 GitHub owner / repo / 檔案路徑")
        }
        let encodedPath = path.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/contents/\(encodedPath)") else {
            throw LibrarySyncError(message: "GitHub repo 路徑無效")
        }
        return url
    }

    private func githubRequest(url: URL, method: String) throws -> URLRequest {
        guard let token = CredentialKeychain.get(service: Self.githubKeychainService,
                                                 account: "token"), !token.isEmpty else {
            throw LibrarySyncError(message: "尚未填 GitHub token（設定頁「同步」區填入，存 Keychain）")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    /// 取得遠端檔案目前的 sha（不存在回 nil）。
    private func githubCurrentSHA() async throws -> String? {
        var components = URLComponents(url: try githubContentsURL(), resolvingAgainstBaseURL: false)
        let branch = githubBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.isEmpty {
            components?.queryItems = [URLQueryItem(name: "ref", value: branch)]
        }
        guard let url = components?.url else {
            throw LibrarySyncError(message: "GitHub repo 路徑無效")
        }
        let (data, http) = try await perform(try githubRequest(url: url, method: "GET"))
        if http.statusCode == 404 { return nil }
        try checkGithub(http: http)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return json?["sha"] as? String
    }

    private func githubUpload(data: Data) async throws {
        let sha = try await githubCurrentSHA()
        var body: [String: Any] = [
            "message": "NeriPlayer sync \(ISO8601DateFormatter().string(from: Date()))",
            "content": data.base64EncodedString()
        ]
        let branch = githubBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.isEmpty { body["branch"] = branch }
        if let sha { body["sha"] = sha }
        var request = try githubRequest(url: try githubContentsURL(), method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, http) = try await perform(request)
        try checkGithub(http: http)
    }

    private func githubDownload() async throws -> Data {
        var components = URLComponents(url: try githubContentsURL(), resolvingAgainstBaseURL: false)
        let branch = githubBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.isEmpty {
            components?.queryItems = [URLQueryItem(name: "ref", value: branch)]
        }
        guard let url = components?.url else {
            throw LibrarySyncError(message: "GitHub repo 路徑無效")
        }
        var request = try githubRequest(url: url, method: "GET")
        // raw media type 直接拿檔案內容，避免 base64 與 1MB 限制
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        let (data, http) = try await perform(request)
        if http.statusCode == 404 {
            throw LibrarySyncError(message: "GitHub repo 裡還沒有同步檔案，請先在另一臺裝置上傳，或檢查 repo / 分支 / 路徑")
        }
        try checkGithub(http: http)
        return data
    }

    private func checkGithub(http: HTTPURLResponse) throws {
        guard !(200..<300).contains(http.statusCode) else { return }
        switch http.statusCode {
        case 401:
            throw LibrarySyncError(message: "GitHub token 無效或已過期（HTTP 401），請重新產生 token（需 repo Contents 讀寫許可權）")
        case 403:
            throw LibrarySyncError(message: "GitHub 拒絕請求（HTTP 403）：token 許可權不足或觸發 rate limit")
        case 404:
            throw LibrarySyncError(message: "找不到 GitHub repo 或分支（HTTP 404），請檢查 owner / repo / 分支，且 token 需能存取該 repo")
        case 409, 422:
            throw LibrarySyncError(message: "GitHub 檔案版本衝突（HTTP \(http.statusCode)），請再按一次上傳（會重新讀取最新版本）")
        default:
            throw LibrarySyncError(message: "GitHub API 錯誤（HTTP \(http.statusCode)）")
        }
    }

    // MARK: - WebDAV

    private func webdavRequest(method: String) throws -> URLRequest {
        let urlText = webdavURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlText),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            throw LibrarySyncError(message: "WebDAV URL 格式不正確，請填同步檔案的完整 URL（如 https://dav.example.com/neriplayer-sync.json）")
        }
        guard let password = CredentialKeychain.get(service: Self.webdavKeychainService,
                                                    account: "password") else {
            throw LibrarySyncError(message: "尚未填 WebDAV 密碼（設定頁「同步」區填入，存 Keychain）")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let credentials = "\(webdavUsername):\(password)"
        request.setValue("Basic \(Data(credentials.utf8).base64EncodedString())",
                         forHTTPHeaderField: "Authorization")
        return request
    }

    private func webdavUpload(data: Data) async throws {
        var request = try webdavRequest(method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        var (_, http) = try await perform(request)
        if http.statusCode == 409 {
            // 父目錄不存在：嘗試 MKCOL 建目錄後重試一次
            if try await webdavMakeParentCollection() {
                var retry = try webdavRequest(method: "PUT")
                retry.setValue("application/json", forHTTPHeaderField: "Content-Type")
                retry.httpBody = data
                (_, http) = try await perform(retry)
            }
        }
        try checkWebdav(http: http)
    }

    private func webdavMakeParentCollection() async throws -> Bool {
        let urlText = webdavURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlText) else { return false }
        let parent = url.deletingLastPathComponent()
        guard parent.path != "/" && !parent.path.isEmpty else { return false }
        var request = try webdavRequest(method: "MKCOL")
        request.url = parent
        let (_, http) = try await perform(request)
        return (200..<300).contains(http.statusCode) || http.statusCode == 405
    }

    private func webdavDownload() async throws -> Data {
        let (data, http) = try await perform(try webdavRequest(method: "GET"))
        if http.statusCode == 404 {
            throw LibrarySyncError(message: "WebDAV 上還沒有同步檔案，請先在另一臺裝置上傳，或檢查 URL")
        }
        try checkWebdav(http: http)
        return data
    }

    private func checkWebdav(http: HTTPURLResponse) throws {
        guard !(200..<300).contains(http.statusCode) else { return }
        switch http.statusCode {
        case 401, 403:
            throw LibrarySyncError(message: "WebDAV 帳號或密碼錯誤 / 無許可權（HTTP \(http.statusCode)）")
        case 409:
            throw LibrarySyncError(message: "WebDAV 父目錄不存在且無法自動建立（HTTP 409），請先在伺服器建好目錄")
        case 507:
            throw LibrarySyncError(message: "WebDAV 空間不足（HTTP 507）")
        default:
            throw LibrarySyncError(message: "WebDAV 伺服器錯誤（HTTP \(http.statusCode)）")
        }
    }

    // MARK: - Transport

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LibrarySyncError(message: "同步伺服器回應異常")
            }
            return (data, http)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as LibrarySyncError {
            throw error
        } catch {
            throw LibrarySyncError(message: "同步連線失敗：\(error.localizedDescription)")
        }
    }
}
