import Foundation
import Combine

/// Errors from the LTW (Listen Together Worker) protocol client.
enum LTWError: LocalizedError {
    case invalidServerURL
    case invalidInvite(String)
    case invalidNickname
    case httpError(Int, String?)
    case notOK(String?)
    case notConnected
    case badMessage

    var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "一起聽服務端地址無效"
        case .invalidInvite(let msg): return msg
        case .invalidNickname: return "暱稱需為 1-24 位中文、字母或數字"
        case .httpError(let code, let msg):
            if let msg, !msg.isEmpty { return "\(LTWError.friendly(msg))（HTTP \(code)）" }
            return "伺服器返回 HTTP \(code)"
        case .notOK(let msg):
            guard let msg, !msg.isEmpty else { return "請求被伺服器拒絕" }
            return LTWError.friendly(msg)
        case .notConnected: return "房間未連線"
        case .badMessage: return "伺服器響應格式錯誤"
        }
    }

    /// 把 NeriPlayer-LTW Worker 的英文錯誤轉成可操作的中文提示。
    static func friendly(_ raw: String) -> String {
        let s = raw.lowercased()
        if s.contains("room not initialized") || s.contains("room_not_found") || s.contains("room not found") {
            return "房間不存在或已關閉，請確認邀請連結是否最新"
        }
        if s.contains("member_secret") || s.contains("member secret") {
            return "伺服器還留著你先前在這個房間的成員紀錄，舊紀錄已失效；請再點一次加入（App 會自動以新身分重新加入），或請房主重新複製邀請連結"
        }
        if s.contains("join secret") || s.contains("invalid secret") || s.contains("invalid_secret") {
            return "邀請金鑰無效或已過期，請讓房主重新複製邀請連結"
        }
        if s.contains("room closed") || s.contains("room_closed") {
            return "房間已關閉"
        }
        if s.contains("room full") || s.contains("too many members") {
            return "房間人數已滿"
        }
        if s.contains("nickname") {
            return "暱稱不合法：需為 1-24 位中文、字母或數字"
        }
        if s.contains("user uuid") || s.contains("useruuid") {
            return "裝置身份標識無效，請重試"
        }
        return raw
    }
}

/// A decoded event coming from the worker via WebSocket.
enum LTWEvent {
    case welcome(role: String, state: RoomState?, expectedPositionMs: Int64?, nowMs: Int64?)
    case stateUpdated(state: RoomState?, expectedPositionMs: Int64?, nowMs: Int64?, causedBy: [String: Any]?)
    case controlResult(ok: Bool, message: String?, causedBy: [String: Any]?)
    case roomSuspended(state: RoomState?)
    case roomResumed(state: RoomState?)
    case roomClosed(reason: String?)
    /// 本地殘留的舊房間狀態已被清除（伺服器未確認在房/重連耗盡），
    /// 與 roomClosed 不同：不暫停本機播放，只退出房間身分。
    case roomStaleCleared(reason: String?)
    case pong(nowMs: Int64)
    case error(String)
}

/// 本地播放快照，供房主心跳與事件負載使用。
struct LTWLocalPlayback {
    var track: Track?
    var queue: [Track]
    var currentIndex: Int
    var positionMs: Int64
    var isPlaying: Bool
    var repeatMode: Int
    var shuffleEnabled: Bool
}

/// Client for the NeriPlayer Listen Together Worker protocol.
/// 對齊原版 modules/listentogether：
/// - 預設伺服器 `https://neriplayer.hancat.work/`
/// - 邀請連結 `neriplayer://listen-together/join?roomId=...&secret=...&[baseUrl=...]&[inviter=...]`
/// - HTTP: POST /api/rooms、POST /api/rooms/{roomId}/join、GET /api/rooms/{roomId}/state、POST /api/rooms/{roomId}/leave
/// - WebSocket: 由響應 wsUrl 提供（或 `/api/rooms/{roomId}/ws?token=...`）
@MainActor
final class LTWClient: NSObject, ObservableObject {

    static let defaultServer = "https://neriplayer.hancat.work"

    // MARK: Published state
    @Published private(set) var isConnected = false
    @Published private(set) var isConnecting = false
    @Published private(set) var myRole: String = "listener"
    @Published private(set) var roomState: RoomState?
    @Published private(set) var roomId: String?
    @Published private(set) var joinSecret: String?
    @Published private(set) var lastError: String?
    /// serverNow - localNow
    @Published private(set) var serverTimeOffsetMs: Int64 = 0
    @Published private(set) var serverNowMs: Int64 = 0

    /// 本地持有房間身分（可能正在重連；伺服器確認見 isPresenceLive）
    var isInRoom: Bool { roomId != nil }
    /// 伺服器近期確認過在房（welcome/狀態更新/pong 45 秒內且 WS 連線中）。
    /// 背景被系統凍結後 WS 已死、成員已被伺服器移除時這裡會是 false，
    /// 前景恢復時據此驗證，驗不過就清除殘留狀態，不顯示幽靈房間。
    var isPresenceLive: Bool {
        guard isConnected, let at = lastServerConfirmedAt else { return false }
        return Date().timeIntervalSince(at) < 45
    }
    private(set) var lastServerConfirmedAt: Date?
    var isController: Bool { myRole == "controller" }
    var serverDisplayName: String {
        if LTWClient.isDefaultServer(serverBase) { return "官方預設" }
        return serverBase.replacingOccurrences(of: "https://", with: "")
    }

    var onEvent: ((LTWEvent) -> Void)?
    /// 由 AppCoordinator 注入，用於心跳/請求事件中帶上本地播放進度
    var playbackProvider: (() -> LTWLocalPlayback)?

    // MARK: Identity
    let userUuid: String
    /// 目前房間實際使用的成員身分。重加入伺服器還記得舊成員紀錄的
    /// 房間時，可能改用新身分（member_secret_required 自動重試），
    /// 成員比對/causedBy 判斷必須用這個，不能用固定的 userUuid。
    private(set) var activeUserUuid: String
    private(set) var nickname: String

    // MARK: Private
    private var serverBase: String = LTWClient.defaultServer
    private var token: String?
    private var memberSecret: String?
    private var wsUrl: String?
    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession!
    private var wsGeneration = 0
    private var eventCounter: Int64 = 0
    private var shouldReconnect = false
    private var isLeaving = false
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?

    init(userUuid: String? = nil, nickname: String? = nil) {
        // 冷啟動一律不在任何房間：房間身分只存在記憶體，絕不從
        // UserDefaults 恢復（防舊版本/未來改版留下幽靈房間狀態）。
        for key in ["ltw_room_id", "ltw_room_state", "ltw_token", "ltw_join_secret"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        let storedUUID = UserDefaults.standard.string(forKey: "ltw_user_uuid")
        let resolved = (userUuid ?? storedUUID ?? UUID().uuidString).trimmingCharacters(in: .whitespacesAndNewlines)
        self.userUuid = resolved.lowercased()
        self.activeUserUuid = self.userUuid
        UserDefaults.standard.set(self.userUuid, forKey: "ltw_user_uuid")

        let storedNick = UserDefaults.standard.string(forKey: "ltw_nickname") ?? ""
        self.nickname = LTWClient.sanitizeNickname(nickname ?? storedNick) ?? LTWClient.defaultNickname()
        UserDefaults.standard.set(self.nickname, forKey: "ltw_nickname")
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    deinit {
        reconnectTask?.cancel()
        pingTask?.cancel()
        heartbeatTask?.cancel()
    }

    // MARK: - Helpers
    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    static func normalizeBase(_ raw: String?) -> String {
        var s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return defaultServer }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func isDefaultServer(_ base: String) -> Bool {
        return normalizeBase(base).lowercased() == defaultServer.lowercased()
    }

    static func defaultNickname() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6).uppercased()
        return "Neri\(hex)"
    }

    static func sanitizeNickname(_ raw: String?) -> String? {
        let t = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 24 else { return nil }
        for scalar in t.unicodeScalars {
            let v = scalar.value
            let isDigit = v >= 48 && v <= 57
            let isUpper = v >= 65 && v <= 90
            let isLower = v >= 97 && v <= 122
            let isHan = (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF)
            if !(isDigit || isUpper || isLower || isHan) { return nil }
        }
        return t
    }

    static func isValidRoomId(_ raw: String) -> Bool {
        let up = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return up.range(of: "^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$", options: .regularExpression) != nil
    }

    /// 更新暱稱（下次建房/入房生效）。
    func updateNickname(_ raw: String) throws {
        guard let clean = LTWClient.sanitizeNickname(raw) else { throw LTWError.invalidNickname }
        nickname = clean
        UserDefaults.standard.set(clean, forKey: "ltw_nickname")
    }

    // MARK: - Invite parsing / building
    struct ParsedInvite {
        let roomId: String
        let joinSecret: String
        let baseUrl: String?
        let inviter: String?
    }

    /// 解析邀請文字：支援原版 `neriplayer://listen-together/join?...`（可夾在分享文案裡）、
    /// 含 roomId/secret 的連結，以及簡單的 `ROOMID:SECRET`。
    func parseInvite(_ raw: String) throws -> ParsedInvite {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LTWError.invalidInvite("請貼上邀請連結或房間號:金鑰") }

        var candidate = text
        let pattern = "neriplayer(?:-debug)?://listen-together/join\\?[^\\s]+"
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range, in: text) {
            candidate = String(text[range])
            // 分享文案常在連結後直接接標點，避免把標點黏進金鑰
            while let last = candidate.last, "。，、）】」』\"'".contains(last) {
                candidate.removeLast()
            }
        }

        if let comps = URLComponents(string: candidate), let items = comps.queryItems, !items.isEmpty {
            let room = (items.first(where: { $0.name == "roomId" || $0.name == "room" })?.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            let secret = (items.first(where: {
                ["secret", "joinSecret", "join_secret", "memberSecret"].contains($0.name)
            })?.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let base = (items.first(where: { $0.name == "baseUrl" })?.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let inviter = items.first(where: { $0.name == "inviter" })?.value
            if !room.isEmpty || !secret.isEmpty {
                guard LTWClient.isValidRoomId(room) else {
                    throw LTWError.invalidInvite("邀請連結裡的房間號無效（需為 6 位字母數字）")
                }
                guard !secret.isEmpty, secret.count <= 256 else {
                    throw LTWError.invalidInvite("邀請連結裡缺少金鑰（secret），無法加入。請請房主用最新版 App 重新複製完整邀請連結再貼上")
                }
                var baseUrl: String? = nil
                if !base.isEmpty {
                    let normalized = LTWClient.normalizeBase(base)
                    if normalized.lowercased().hasPrefix("https://") {
                        baseUrl = normalized
                    }
                }
                return ParsedInvite(roomId: room, joinSecret: secret, baseUrl: baseUrl, inviter: inviter)
            }
        }

        // Fallback: ROOMID:SECRET
        if !text.contains("://"), let idx = text.firstIndex(of: ":") {
            let room = String(text[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let secret = String(text[text.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if LTWClient.isValidRoomId(room), !secret.isEmpty, secret.count <= 256 {
                return ParsedInvite(roomId: room, joinSecret: secret, baseUrl: nil, inviter: nil)
            }
        }
        throw LTWError.invalidInvite("無法識別邀請連結。請貼上安卓/桌面端分享的 neriplayer://listen-together/join?... 連結，或「房間號:金鑰」")
    }

    func makeInviteLink(roomId: String, joinSecret: String?) -> String {
        let secret = joinSecret ?? ""
        var comps = URLComponents()
        comps.scheme = "neriplayer"
        comps.host = "listen-together"
        comps.path = "/join"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "roomId", value: roomId.uppercased()),
            URLQueryItem(name: "secret", value: secret),
            URLQueryItem(name: "inviter", value: nickname)
        ]
        if !LTWClient.isDefaultServer(serverBase) {
            items.append(URLQueryItem(name: "baseUrl", value: serverBase))
        }
        comps.queryItems = items
        return comps.string ?? "neriplayer://listen-together/join?roomId=\(roomId)&secret=\(secret)"
    }

    // MARK: - Create room (controller)
    func createRoom(server: String?, snapshot: InitialSnapshot) async throws -> String {
        // 已有舊房間身分（可能已是幽靈狀態）先完整退出再建新房，
        // 避免舊 WS/重連任務與新房間互相覆蓋、或被舊狀態擋住。
        if roomId != nil { await leave() }
        configure(server: server)
        guard URL(string: serverBase) != nil else { throw LTWError.invalidServerURL }

        let body: [String: Any] = [
            "userUuid": userUuid,
            "nickname": nickname,
            "initialSnapshot": try encodeToJSONObject(snapshot)
        ]
        let resp: RoomResponse = try await post(path: "/api/rooms", body: body)
        guard resp.ok else { throw LTWError.notOK(resp.error) }
        guard let rid = resp.roomId, let ws = resolveWsUrl(resp, roomId: rid, token: resp.token) else {
            throw LTWError.notOK(resp.error ?? "伺服器未返回房間/連線資訊")
        }

        self.activeUserUuid = userUuid
        self.roomId = rid
        self.token = resp.token
        self.memberSecret = resp.memberSecret
        self.joinSecret = resp.joinSecret
        self.myRole = resp.role ?? "controller"
        self.roomState = resp.state
        self.wsUrl = ws
        self.lastError = nil
        self.shouldReconnect = true
        self.reconnectAttempt = 0

        saveRoomCredential(base: serverBase, roomId: rid, userUuid: userUuid,
                           memberSecret: resp.memberSecret)
        try connect(wsUrl: ws)
        return makeInviteLink(roomId: rid, joinSecret: resp.joinSecret)
    }

    // MARK: - Per-room member credential persistence
    //
    // 伺服器記得成員身分：同一個 userUuid 重新加入先前待過的房間時，
    // 會要求 memberSecret（HTTP 403 member_secret_required），只帶
    // joinSecret 會被拒。memberSecret 以前只存在記憶體，App 被殺/重開
    // 就遺失，於是「還在舊房間」又「加不進房間」。現在把每個房間的
    // (userUuid, memberSecret) 持久化，重加入時帶上；若舊紀錄已失效
    // 仍被拒，自動改用全新身分重新加入一次。

    private struct RoomCredential: Codable {
        var userUuid: String
        var memberSecret: String?
    }

    private func credentialKey(base: String, roomId: String) -> String {
        "ltw_room_cred_\(base)_\(roomId.uppercased())"
    }

    private func loadRoomCredential(base: String, roomId: String) -> RoomCredential? {
        guard let data = UserDefaults.standard.data(
            forKey: credentialKey(base: base, roomId: roomId)) else { return nil }
        return try? JSONDecoder().decode(RoomCredential.self, from: data)
    }

    private func saveRoomCredential(base: String, roomId: String,
                                    userUuid: String, memberSecret: String?) {
        let cred = RoomCredential(userUuid: userUuid, memberSecret: memberSecret)
        if let data = try? JSONEncoder().encode(cred) {
            UserDefaults.standard.set(data, forKey: credentialKey(base: base, roomId: roomId))
        }
    }

    // MARK: - Join room (listener)
    func joinRoom(server: String?, invite rawInvite: String) async throws {
        let invite = try parseInvite(rawInvite)
        // 加入新房間前先退出舊房間（幽靈狀態也一樣清掉並通知伺服器），
        // 否則 RoomView 只顯示舊房間、舊連線還會把狀態蓋回來，加不進新房。
        if roomId != nil { await leave() }

        // 邀請自帶 baseUrl 優先；否則使用者自定義伺服器；再否則預設官方伺服器
        let base: String
        if let inviteBase = invite.baseUrl {
            base = inviteBase
        } else if let s = server?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            base = LTWClient.normalizeBase(s)
        } else {
            base = LTWClient.defaultServer
        }
        configure(server: base)

        // 先用這個房間保存過的成員身分（重加入同一房間需 memberSecret）；
        // 沒有保存過就用裝置固定身分首次加入。
        let stored = loadRoomCredential(base: base, roomId: invite.roomId)
        do {
            try await performJoin(invite: invite, base: base,
                                  joinUuid: stored?.userUuid ?? userUuid,
                                  memberSecret: stored?.memberSecret)
        } catch let error as LTWError where Self.isMemberSecretError(error) {
            // 伺服器還記得舊成員紀錄但我們的 memberSecret 已遺失/失效：
            // 改用全新身分重新加入，不讓使用者卡在 member_secret_required。
            let freshUuid = UUID().uuidString.lowercased()
            try await performJoin(invite: invite, base: base,
                                  joinUuid: freshUuid, memberSecret: nil)
        }
    }

    private static func isMemberSecretError(_ error: LTWError) -> Bool {
        switch error {
        case .httpError(_, let msg), .notOK(let msg):
            return (msg ?? "").lowercased().contains("member_secret")
                || (msg ?? "").lowercased().contains("member secret")
        default:
            return false
        }
    }

    private func performJoin(invite: ParsedInvite, base: String,
                             joinUuid: String, memberSecret: String?) async throws {
        var body: [String: Any] = [
            "userUuid": joinUuid,
            "nickname": nickname,
            "joinSecret": invite.joinSecret
        ]
        if let memberSecret, !memberSecret.isEmpty {
            body["memberSecret"] = memberSecret
        }

        let resp: RoomResponse = try await post(path: "/api/rooms/\(invite.roomId)/join", body: body)
        guard resp.ok else { throw LTWError.notOK(resp.error ?? "加入房間失敗") }
        let rid = resp.roomId ?? invite.roomId
        guard let ws = resolveWsUrl(resp, roomId: rid, token: resp.token) else {
            throw LTWError.notOK("伺服器未返回 WebSocket 地址")
        }

        self.activeUserUuid = joinUuid
        self.roomId = rid
        self.token = resp.token
        self.memberSecret = resp.memberSecret ?? memberSecret
        self.joinSecret = resp.joinSecret ?? invite.joinSecret
        self.myRole = resp.role ?? "listener"
        self.roomState = resp.state
        self.wsUrl = ws
        self.lastError = nil
        self.shouldReconnect = true
        self.reconnectAttempt = 0
        saveRoomCredential(base: base, roomId: rid, userUuid: joinUuid,
                           memberSecret: self.memberSecret)

        try connect(wsUrl: ws)
    }

    private func configure(server: String?) {
        serverBase = LTWClient.normalizeBase(server)
    }

    private func resolveWsUrl(_ resp: RoomResponse, roomId: String, token: String?) -> String? {
        if let u = resp.wsUrl, !u.isEmpty { return u }
        guard let tok = token, !tok.isEmpty,
              var comps = URLComponents(string: "\(serverBase)/api/rooms/\(roomId)/ws") else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: tok)]
        guard let url = comps.url, var wsComps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        wsComps.scheme = (wsComps.scheme?.lowercased() == "https") ? "wss" : "ws"
        return wsComps.string
    }

    // MARK: - Leave / stale cleanup

    /// 清除全部本地房間身分（不通知伺服器）。幽靈房間、房間關閉、
    /// 重連耗盡、前景驗證失敗共用，確保 UI 與邏輯立刻回到未入房。
    private func clearRoomState(error: String? = nil) {
        shouldReconnect = false
        reconnectTask?.cancel(); reconnectTask = nil
        disconnectSocket()
        roomId = nil
        token = nil
        memberSecret = nil
        joinSecret = nil
        roomState = nil
        wsUrl = nil
        isConnected = false
        isConnecting = false
        myRole = "listener"
        lastServerConfirmedAt = nil
        reconnectAttempt = 0
        lastError = error
    }

    /// 同步清除本地房間身分並回傳通知伺服器所需的資訊，讓 UI 立刻
    /// 退出房間（不等網路），之後再呼叫 notifyLeave 通知伺服器。
    func detachRoomForLeave() -> (roomId: String, token: String, base: String)? {
        guard let rid = roomId, let tok = token else {
            clearRoomState()
            return nil
        }
        let base = serverBase
        clearRoomState()
        return (rid, tok, base)
    }

    func notifyLeave(_ detached: (roomId: String, token: String, base: String)) async {
        guard let url = URL(string: "\(detached.base)/api/rooms/\(detached.roomId)/leave")
        else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(detached.token)", forHTTPHeaderField: "Authorization")
        req.httpBody = Data("{}".utf8)
        req.timeoutInterval = 8
        _ = try? await urlSession.dataTask(for: req)
    }

    func leave() async {
        isLeaving = true
        if let detached = detachRoomForLeave() {
            await notifyLeave(detached)
        }
        isLeaving = false
    }

    /// 前景恢復時驗證房間身分：App 在背景被凍結/被殺後重開，本地可能
    /// 還留著 roomId，但伺服器早已把成員移除（幽靈房間）。向伺服器
    /// 查狀態確認自己仍在成員名單才算真在房並重連 WS；查不到/不在
    /// 名單就清除殘留狀態，讓使用者能直接加入新房間。
    func validatePresenceOnForeground() async {
        guard let rid = roomId else { return }
        if isPresenceLive { return }
        do {
            let resp = try await fetchRoomState(roomId: rid)
            let members = resp.state?.members ?? []
            let stillMember = resp.ok && (members.isEmpty
                || members.contains { $0.userUuid.lowercased() == activeUserUuid })
            guard stillMember else {
                clearRoomState(error: "已不在先前的房間，已清除舊房間狀態")
                onEvent?(.roomStaleCleared(reason: "已不在先前的房間"))
                return
            }
            if let st = resp.state {
                roomState = st
                onEvent?(.stateUpdated(state: st,
                                       expectedPositionMs: resp.expectedPositionMs,
                                       nowMs: resp.serverNowMs, causedBy: nil))
            }
            lastServerConfirmedAt = Date()
            if !isConnected, let ws = wsUrl {
                reconnectAttempt = 0
                shouldReconnect = true
                try? connect(wsUrl: ws)
            }
        } catch let error as LTWError {
            if case .httpError(let status, _) = error,
               [401, 403, 404].contains(status) {
                clearRoomState(error: "已不在先前的房間，已清除舊房間狀態")
                onEvent?(.roomStaleCleared(reason: "已不在先前的房間"))
            } else if !isConnected {
                scheduleReconnect()
            }
        } catch {
            if !isConnected { scheduleReconnect() }
        }
    }

    // MARK: - WebSocket
    private func connect(wsUrl: String) throws {
        guard let url = URL(string: wsUrl) else { throw LTWError.invalidServerURL }
        stopLoops()
        wsGeneration += 1
        let gen = wsGeneration
        webSocket?.cancel(with: .goingAway, reason: nil)
        let task = urlSession.webSocketTask(with: url)
        task.maximumMessageSize = 2 * 1024 * 1024
        webSocket = task
        self.wsUrl = wsUrl
        isConnecting = true
        task.resume()
        receiveLoop(gen: gen)
    }

    private func receiveLoop(gen: Int) {
        guard gen == wsGeneration, let ws = webSocket else { return }
        ws.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    Task { @MainActor in self.handleText(text) }
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        Task { @MainActor in self.handleText(text) }
                    }
                @unknown default:
                    break
                }
                Task { @MainActor in self.receiveLoop(gen: gen) }
            case .failure(let error):
                Task { @MainActor in
                    if gen == self.wsGeneration { self.handleSocketFailure(error) }
                }
            }
        }
    }

    private func disconnectSocket() {
        stopLoops()
        wsGeneration += 1
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        isConnected = false
        isConnecting = false
    }

    private func handleSocketFailure(_ error: Error) {
        guard !isLeaving else { return }
        isConnected = false
        isConnecting = false
        stopLoops()
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            return
        }
        lastError = error.localizedDescription
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard shouldReconnect, roomId != nil, reconnectTask == nil else { return }
        reconnectAttempt += 1
        if reconnectAttempt > 10 {
            // 重連耗盡還留著 roomId 就是幽靈房間：清除身分，
            // UI 回到未入房，使用者可直接建立/加入新房間。
            clearRoomState(error: "與房間的連線已斷開，已退出舊房間，可重新加入")
            onEvent?(.roomStaleCleared(reason: "與房間的連線已斷開"))
            return
        }
        let delay = min(pow(2.0, Double(min(reconnectAttempt, 4))), 10.0)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            await self.reconnectNow()
        }
    }

    private func reconnectNow() async {
        guard shouldReconnect, let rid = roomId else { return }
        do {
            let resp = try await fetchRoomState(roomId: rid)
            let members = resp.state?.members ?? []
            let stillMember = resp.ok && (members.isEmpty
                || members.contains { $0.userUuid.lowercased() == activeUserUuid })
            guard stillMember else {
                clearRoomState(error: "已不在先前的房間，已清除舊房間狀態")
                onEvent?(.roomStaleCleared(reason: "已不在先前的房間"))
                return
            }
            if let st = resp.state {
                roomState = st
                onEvent?(.stateUpdated(state: st, expectedPositionMs: resp.expectedPositionMs, nowMs: resp.serverNowMs, causedBy: nil))
            }
            lastServerConfirmedAt = Date()
        } catch let error as LTWError {
            if case .httpError(let status, _) = error,
               [401, 403, 404].contains(status) {
                clearRoomState(error: "已不在先前的房間，已清除舊房間狀態")
                onEvent?(.roomStaleCleared(reason: "已不在先前的房間"))
                return
            }
            // 網路暫時失敗：照常嘗試 WS 重連，耗盡後由 scheduleReconnect 清除
        } catch {
            // 同上
        }
        guard shouldReconnect, roomId != nil, let ws = wsUrl else { return }
        do {
            try connect(wsUrl: ws)
        } catch {
            scheduleReconnect()
        }
    }

    private func fetchRoomState(roomId: String) async throws -> StateResponse {
        guard let token, let url = URL(string: "\(serverBase)/api/rooms/\(roomId)/state") else {
            throw LTWError.invalidServerURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await urlSession.dataTask(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status < 200 || status >= 300 {
            throw LTWError.httpError(status, String(data: data, encoding: .utf8))
        }
        do {
            return try JSONDecoder().decode(StateResponse.self, from: data)
        } catch {
            throw LTWError.badMessage
        }
    }

    // MARK: - Message handling
    private func handleText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        let localNow = LTWClient.nowMs()
        if let now = (obj["nowMs"] as? NSNumber)?.int64Value {
            serverTimeOffsetMs = now - localNow
            serverNowMs = now
        }
        let expected = (obj["expectedPositionMs"] as? NSNumber)?.int64Value
        let nowMs = (obj["nowMs"] as? NSNumber)?.int64Value

        switch type {
        case "welcome":
            let role = obj["role"] as? String ?? myRole
            self.myRole = role
            let state = Self.decodeRoomState(obj["state"])
            if let state { self.roomState = state }
            isConnected = true
            isConnecting = false
            reconnectAttempt = 0
            lastServerConfirmedAt = Date()
            if role == "controller" { startHeartbeatLoop() }
            onEvent?(.welcome(role: role, state: state, expectedPositionMs: expected, nowMs: nowMs))

        case "room_state_updated":
            lastServerConfirmedAt = Date()
            let state = Self.decodeRoomState(obj["state"])
            if let state { self.roomState = state }
            let causedBy = obj["causedBy"] as? [String: Any]
            onEvent?(.stateUpdated(state: state, expectedPositionMs: expected, nowMs: nowMs, causedBy: causedBy))

        case "room_suspended":
            let state = Self.decodeRoomState(obj["state"])
            if let state { self.roomState = state }
            onEvent?(.roomSuspended(state: state))

        case "room_resumed":
            let state = Self.decodeRoomState(obj["state"])
            if let state { self.roomState = state }
            onEvent?(.roomResumed(state: state))

        case "room_closed":
            let state = Self.decodeRoomState(obj["state"])
            let reason = (obj["message"] as? String) ?? state?.closedReason
            // 房間已關閉就清掉本地身分，不留幽靈房間擋住加入新房
            clearRoomState()
            onEvent?(.roomClosed(reason: reason))

        case "control_result", "ack":
            let result = obj["result"] as? [String: Any]
            let ok = (obj["ok"] as? Bool) ?? (result?["ok"] as? Bool) ?? true
            let msg = (result?["error"] as? String) ?? (obj["message"] as? String)
            if !ok, let msg, !msg.isEmpty { lastError = msg }
            onEvent?(.controlResult(ok: ok, message: msg, causedBy: obj["causedBy"] as? [String: Any]))

        case "np_pong", "pong":
            lastServerConfirmedAt = Date()
            onEvent?(.pong(nowMs: nowMs ?? localNow))

        case "error":
            let msg = (obj["message"] as? String) ?? "未知錯誤"
            lastError = msg
            onEvent?(.error(msg))

        default:
            break
        }
    }

    private static func decodeRoomState(_ value: Any?) -> RoomState? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(RoomState.self, from: data)
    }

    // MARK: - Loops (ping / heartbeat)
    private func startPingLoop() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { break }
                self.sendPing()
            }
        }
    }

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, !Task.isCancelled else { break }
                guard self.isConnected, self.myRole == "controller" else { continue }
                self.sendHeartbeat()
            }
        }
    }

    private func stopLoops() {
        pingTask?.cancel(); pingTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
    }

    private func sendPing() {
        guard let ws = webSocket else { return }
        let text = "{\"type\":\"np_ping\",\"t\":\(LTWClient.nowMs())}"
        ws.send(.string(text)) { _ in }
    }

    private func sendHeartbeat() {
        guard isConnected, myRole == "controller" else { return }
        let p = playbackProvider?()
        var fields: [String: Any] = [
            "state": (p?.isPlaying ?? false) ? "playing" : "paused",
            "positionMs": max(0, p?.positionMs ?? 0)
        ]
        if let p {
            fields["currentIndex"] = p.currentIndex
            fields["repeatMode"] = p.repeatMode
            fields["shuffleEnabled"] = p.shuffleEnabled
            if let t = p.track, let d = encodeTrack(t) { fields["track"] = d }
        }
        sendEvent("HEARTBEAT", fields: fields)
    }

    // MARK: - Event sending
    private func sendEvent(_ type: String, fields: [String: Any] = [:]) {
        guard let ws = webSocket, isConnected else {
            lastError = LTWError.notConnected.errorDescription
            return
        }
        eventCounter += 1
        var evt: [String: Any] = [
            "type": type,
            "eventId": "evt-\(LTWClient.nowMs())-\(UUID().uuidString)",
            "clientTimeMs": LTWClient.nowMs(),
            "clientInstanceId": userUuid,
            "clientSequence": eventCounter
        ]
        for (k, v) in fields { evt[k] = v }
        guard JSONSerialization.isValidJSONObject(evt),
              let data = try? JSONSerialization.data(withJSONObject: evt),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { [weak self] err in
            if let err { Task { @MainActor in self?.lastError = err.localizedDescription } }
        }
    }

    private func encodeTrack(_ track: Track) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(track),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private func encodeQueue(_ queue: [Track]) -> [[String: Any]] {
        queue.compactMap { encodeTrack($0) }
    }

    private func encodeToJSONObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LTWError.badMessage
        }
        return obj
    }

    private func requestType(_ base: String) -> String {
        return myRole == "controller" ? base : "REQUEST_\(base)"
    }

    // MARK: - Control events
    func sendPlay(positionMs: Int64, track: Track?, queue: [Track], currentIndex: Int,
                  repeatMode: Int, shuffleEnabled: Bool) {
        var fields = playbackFields(positionMs: positionMs, track: track, queue: queue, currentIndex: currentIndex,
                                    repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        fields["shouldPlay"] = true
        fields["state"] = "playing"
        sendEvent(requestType("PLAY"), fields: fields)
    }

    func sendPause(positionMs: Int64, track: Track?, queue: [Track], currentIndex: Int,
                   repeatMode: Int, shuffleEnabled: Bool) {
        var fields = playbackFields(positionMs: positionMs, track: track, queue: queue, currentIndex: currentIndex,
                                    repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        fields["shouldPlay"] = false
        fields["state"] = "paused"
        sendEvent(requestType("PAUSE"), fields: fields)
    }

    func sendSeek(positionMs: Int64, track: Track?, queue: [Track], currentIndex: Int,
                  shouldPlay: Bool, repeatMode: Int, shuffleEnabled: Bool) {
        var fields = playbackFields(positionMs: positionMs, track: track, queue: queue, currentIndex: currentIndex,
                                    repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        fields["shouldPlay"] = shouldPlay
        fields["state"] = shouldPlay ? "playing" : "paused"
        if let track { fields["requestTrackStableKey"] = track.stableKey }
        sendEvent(requestType("SEEK"), fields: fields)
    }

    func sendSetTrack(track: Track, queue: [Track], currentIndex: Int, positionMs: Int64,
                      shouldPlay: Bool, repeatMode: Int, shuffleEnabled: Bool) {
        var fields = playbackFields(positionMs: positionMs, track: track, queue: queue, currentIndex: currentIndex,
                                    repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        fields["shouldPlay"] = shouldPlay
        fields["state"] = shouldPlay ? "playing" : "paused"
        sendEvent(requestType("SET_TRACK"), fields: fields)
    }

    func sendSetQueue(queue: [Track], currentIndex: Int, positionMs: Int64, shouldPlay: Bool,
                      repeatMode: Int, shuffleEnabled: Bool) {
        let track = (currentIndex >= 0 && currentIndex < queue.count) ? queue[currentIndex] : nil
        var fields = playbackFields(positionMs: positionMs, track: track, queue: queue, currentIndex: currentIndex,
                                    repeatMode: repeatMode, shuffleEnabled: shuffleEnabled)
        fields["shouldPlay"] = shouldPlay
        fields["state"] = shouldPlay ? "playing" : "paused"
        sendEvent(requestType("SET_QUEUE"), fields: fields)
    }

    func sendPlaybackMode(repeatMode: Int, shuffleEnabled: Bool, positionMs: Int64) {
        let p = playbackProvider?()
        var fields: [String: Any] = [
            "repeatMode": repeatMode,
            "shuffleEnabled": shuffleEnabled,
            "positionMs": max(0, positionMs)
        ]
        if let t = p?.track, let d = encodeTrack(t) { fields["track"] = d }
        sendEvent(requestType("PLAYBACK_MODE"), fields: fields)
    }

    func sendTrackFinished(finishedStableKey: String, track: Track?, queue: [Track],
                           currentIndex: Int, shouldPlay: Bool, repeatMode: Int, shuffleEnabled: Bool) {
        var fields: [String: Any] = [
            "finishedTrackStableKey": finishedStableKey,
            "positionMs": 0,
            "shouldPlay": shouldPlay,
            "state": shouldPlay ? "playing" : "paused",
            "repeatMode": repeatMode,
            "shuffleEnabled": shuffleEnabled
        ]
        if myRole == "controller" {
            fields["currentIndex"] = currentIndex
            fields["nextIndex"] = currentIndex
            if let track, let d = encodeTrack(track) { fields["track"] = d }
            if !queue.isEmpty { fields["queue"] = encodeQueue(queue) }
        }
        sendEvent("TRACK_FINISHED", fields: fields)
    }

    func updateSettings(_ settings: RoomSettings) {
        guard let obj = try? encodeToJSONObject(settings) else { return }
        sendEvent("UPDATE_SETTINGS", fields: ["roomSettings": obj])
    }

    private func playbackFields(positionMs: Int64, track: Track?, queue: [Track], currentIndex: Int,
                                repeatMode: Int, shuffleEnabled: Bool) -> [String: Any] {
        var fields: [String: Any] = [
            "positionMs": max(0, positionMs),
            "currentIndex": currentIndex,
            "repeatMode": repeatMode,
            "shuffleEnabled": shuffleEnabled
        ]
        if let track, let d = encodeTrack(track) {
            fields["track"] = d
            fields["requestTrackStableKey"] = track.stableKey
        }
        if !queue.isEmpty { fields["queue"] = encodeQueue(queue) }
        return fields
    }

    // MARK: - HTTP helper
    private func post<T: Decodable>(path: String, body: [String: Any]) async throws -> T {
        guard let url = URL(string: serverBase + path) else { throw LTWError.invalidServerURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await urlSession.dataTask(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status < 200 || status >= 300 {
                let text = String(data: data, encoding: .utf8)
                var serverError: String?
                if let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    serverError = (d["error"] as? String) ?? (d["message"] as? String)
                }
                throw LTWError.httpError(status, serverError ?? text)
            }
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                throw LTWError.badMessage
            }
        } catch let e as LTWError {
            throw e
        } catch {
            throw LTWError.notOK(error.localizedDescription)
        }
    }
}

// MARK: - URLSession async data task (iOS 16 compatible)
extension URLSession {
    func dataTask(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            self.dataTask(with: request) { data, response, error in
                if let error { continuation.resume(throwing: error); return }
                guard let data, let response else {
                    continuation.resume(throwing: LTWError.badMessage); return
                }
                continuation.resume(returning: (data, response))
            }.resume()
        }
    }
}

// MARK: - URLSessionWebSocketDelegate
extension LTWClient: URLSessionWebSocketDelegate {
    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocol: String?) {
        Task { @MainActor in
            guard self.webSocket === webSocketTask else { return }
            self.isConnected = true
            self.isConnecting = false
            self.lastError = nil
            self.reconnectAttempt = 0
            self.startPingLoop()
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor in
            guard self.webSocket === webSocketTask else { return }
            guard !self.isLeaving else { return }
            let reasonText = (reason.flatMap { String(data: $0, encoding: .utf8) }) ?? ""
            self.isConnected = false
            self.isConnecting = false
            self.stopLoops()
            if !reasonText.isEmpty { self.lastError = reasonText }
            self.scheduleReconnect()
        }
    }
}
