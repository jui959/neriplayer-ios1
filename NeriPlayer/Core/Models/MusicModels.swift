import Foundation

// MARK: - Stream quality
enum StreamQuality: String, CaseIterable, Identifiable {
    case standard = "standard"
    case higher = "higher"
    case exhigh = "exhigh"
    case lossless = "lossless"
    case hires = "hires"
    case jyeffect = "jyeffect"
    case sky = "sky"
    case jymaster = "jymaster"

    var id: String { rawValue }

    /// 預設最高音質（不壓縮優先）：超清母帶，會員/地區不足時
    /// 由音質級聯自動降級到帳號可用的最高檔。
    static let highest: StreamQuality = .jymaster

    var label: String {
        switch self {
        case .standard: return "標準"
        case .higher:   return "較高"
        case .exhigh:   return "極高"
        case .lossless: return "無損"
        case .hires:    return "Hi-Res"
        case .jyeffect: return "高畫質臻音"
        case .sky:      return "沉浸環繞聲"
        case .jymaster: return "超清母帶"
        }
    }

    /// 設定頁副標：讓使用者看得出哪檔是不壓縮。
    var detail: String {
        switch self {
        case .standard: return "128kbps"
        case .higher:   return "192kbps"
        case .exhigh:   return "320kbps"
        case .lossless: return "FLAC 無損"
        case .hires:    return "Hi-Res FLAC"
        case .jyeffect: return "臻音"
        case .sky:      return "空間音訊"
        case .jymaster: return "最高 · 不壓縮優先"
        }
    }

    /// 音質高低排名（越大越高），用於判斷實際回傳是否被降級。
    var rank: Int {
        switch self {
        case .standard: return 0
        case .higher:   return 1
        case .exhigh:   return 2
        case .lossless: return 3
        case .hires:    return 4
        case .jyeffect: return 5
        case .sky:      return 6
        case .jymaster: return 7
        }
    }

    var apiLevel: String { rawValue }

    /// 由介面回傳的 level 字串還原檔位（未知回 nil）。
    static func fromApiLevel(_ level: String?) -> StreamQuality? {
        guard let level else { return nil }
        return StreamQuality(rawValue: level.trimmingCharacters(in: .whitespaces).lowercased())
    }
}

// MARK: - Playlist (歌單)
struct Playlist: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let playCount: Int?
    let trackCount: Int?
    let creatorName: String?
    let desc: String?

    var idString: String { String(id) }
}

// MARK: - Favorite playlist (收藏歌單，本地持久化)
/// 跨來源收藏歌單：source = "netease" / "spotify"，id 為來源歌單 ID 字串。
struct FavoritePlaylist: Codable, Identifiable, Hashable {
    var source: String
    var playlistId: String
    var name: String
    var coverUrl: String?
    var creatorName: String?
    var trackCount: Int?

    var id: String { "\(source):\(playlistId)" }

    /// 網易雲歌單（首頁推薦/榜單/我的歌單）
    static func netease(_ pl: Playlist) -> FavoritePlaylist {
        FavoritePlaylist(source: SourceRegistry.neteaseId,
                         playlistId: String(pl.id), name: pl.name,
                         coverUrl: pl.coverUrl, creatorName: pl.creatorName,
                         trackCount: pl.trackCount)
    }

    /// Spotify 歌單
    static func spotify(_ pl: SpotifyPlaylistItem) -> FavoritePlaylist {
        FavoritePlaylist(source: SourceRegistry.spotifyId,
                         playlistId: pl.id, name: pl.name,
                         coverUrl: pl.coverUrl, creatorName: pl.ownerName,
                         trackCount: pl.trackCount)
    }
}

// MARK: - Local playlist (本地自建歌單)
/// 使用者自建的本地歌單（UserDefaults JSON 持久化，見 AppCoordinator.localPlaylists）。
/// 曲目用 Track 模型跨來源儲存（網易雲/B站/YouTube/本地/Spotify 皆可）；
/// 串流 URL 不儲存，播放時重新解析（Spotify 曲目播放時換源，見 playLocalPlaylist）。
struct LocalPlaylist: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var tracks: [Track]
    var createdAtMs: Int64
    var updatedAtMs: Int64

    init(id: String = UUID().uuidString, name: String, tracks: [Track] = []) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        self.id = id
        self.name = name
        self.tracks = tracks
        self.createdAtMs = now
        self.updatedAtMs = now
    }

    /// 歌單封面：第一首有封面的曲目
    var coverUrl: String? {
        tracks.first(where: { !($0.coverUrl ?? "").isEmpty })?.coverUrl
    }
}

// MARK: - Artist (歌手)
struct Artist: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let alias: String?

    var idString: String { String(id) }
}

// MARK: - Album (專輯)
struct Album: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let artistName: String?

    var idString: String { String(id) }
}

// MARK: - Playlist detail (歌單詳情)
struct PlaylistDetail: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let desc: String?
    let creatorName: String?
    let trackCount: Int?
    let tracks: [NeteaseSong]

    var idString: String { String(id) }
}

// MARK: - Ranking (排行榜)
struct Ranking: Identifiable, Hashable {
    let id: Int64
    let name: String
    let coverUrl: String?
    let updateTime: Int64?
    let topSongs: [NeteaseSong]

    var idString: String { String(id) }
}

// MARK: - QR login result
enum QRLoginResult {
    case waiting        // 801 / 802
    case success(cookie: String, uid: Int64?, nickname: String?)
    case expired        // 804
    case failed(String)
}

// MARK: - Search category
enum SearchCategory: Int, CaseIterable, Identifiable {
    case song = 1
    case album = 10
    case artist = 100
    case playlist = 1000

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .song:     return "單曲"
        case .album:    return "專輯"
        case .artist:   return "歌手"
        case .playlist: return "歌單"
        }
    }
}
