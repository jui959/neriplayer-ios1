import Foundation

/// 網易雲無法播放時的替代音源匹配規則，逐條對齊原版 NeriPlayer：
/// - `PlayerManagerNeteaseAutoSourceSwitch.kt`（B 站自動換源查詢、評分、選頁、接受閾值）
/// - `PlayerManagerNeteaseLocalFallback.kt`（本地曲庫匹配：時長容差 8s，標題/歌手精確匹配）
/// - `PlaybackThresholds.kt` 等失敗重試與連續失敗策略
enum AutoSourceSwitch {

    /// 原版 NETEASE_AUTO_SOURCE_SEARCH_LIMIT：每個查詢最多取評分最高的 6 個候選
    static let searchLimit = 6
    /// 原版 NETEASE_AUTO_SOURCE_MIN_ACCEPT_SCORE：候選 + 分 P 得分低於 70 不接受
    static let minAcceptScore = 70
    /// 原版 NETEASE_AUTO_SOURCE_FALLBACK_LIMIT：除主候選外最多保留 2 個備用候選
    static let fallbackLimit = 2
    /// 原版 SONG_URL_RESOLUTION_RETRY_COUNT：瞬時失敗最多重試 5 次
    static let transientRetryCount = 5
    /// 原版 MAX_CONSECUTIVE_FAILURES：連續播放失敗上限
    static let maxConsecutiveFailures = 10
    /// 原版 NETEASE_LOCAL_FALLBACK_DURATION_TOLERANCE_MS：本地匹配時長容差 8 秒
    static let localDurationToleranceMs = 8_000

    // MARK: - 查詢與時長篩選

    /// 原版 buildNeteaseAutoSourceQueries：`歌名 歌手`、`歌手 歌名`、`歌名`，去重並規範化空白。
    static func buildQueries(for track: Track) -> [String] {
        let title = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String] = []
        for raw in ["\(title) \(artist)", "\(artist) \(title)", title] {
            let normalized = normalizeQuery(raw)
            if !normalized.isEmpty && !out.contains(normalized) {
                out.append(normalized)
            }
        }
        return out
    }

    private static func normalizeQuery(_ value: String) -> String {
        value.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// 原版 durationFilterForBiliSearch：按歌曲時長選擇 B 站搜尋時長篩選檔位。
    static func durationFilter(durationMs: Int?) -> Int {
        let durationSec = (durationMs ?? 0) / 1000
        if durationSec <= 0 { return 0 }
        if durationSec < 10 * 60 { return 1 }
        if durationSec < 30 * 60 { return 2 }
        if durationSec < 60 * 60 { return 3 }
        return 4
    }

    // MARK: - 評分（原版 scoreNeteaseAutoBiliText / durationSimilarityScore）

    static func score(track: Track, title: String, author: String, durationSec: Int) -> Int {
        let normalizedTitle = normalizeText(title)
        let normalizedAuthor = normalizeText(author)
        let titleHit = containsText(normalizedTitle, track.name)
        let artistHit = containsText(normalizedTitle, track.artist) || containsText(normalizedAuthor, track.artist)

        var score = 0
        if titleHit {
            score += 55
        } else {
            score += tokenOverlapScore(normalizedTitle, track.name)
        }
        if !track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, artistHit {
            score += 25
        }
        score += durationSimilarityScore(originalDurationMs: track.durationMs ?? 0, candidateDurationSec: durationSec)
        // 伴奏/純音樂版標題與歌手、時長往往和原曲完全一致，裸評分反而最高，
        // 是換源後「只有音樂沒有歌聲」的主因之一：重扣分使其低於接受閾值。
        score += accompanimentPenalty(candidateText: "\(title) \(author)", originalTitle: track.name)
        return score
    }

    /// 無人聲版本關鍵詞（簡繁/英日韓常見寫法）。命中即重扣分；
    /// 原曲標題本身含相同關鍵詞（如原曲就是伴奏/純音樂）時不扣分。
    private static let accompanimentKeywords = [
        "伴奏", "纯音乐", "純音樂", "无人声", "無人聲", "去人声", "去人聲",
        "消音版", "背景音乐", "背景音樂", "伴奏带", "伴奏帶", "卡拉ok", "卡拉OK",
        "instrumental", "offvocal", "karaoke", "minusone", "backingtrack",
        "カラオケ", "노래방", "mr版", "inst版", "铃声版", "鈴聲版", "八音盒", "音乐盒", "音樂盒"
    ]
    /// 需以完整 token 命中才算的短關鍵詞，避免 instant / bgm 誤傷正常標題。
    private static let accompanimentTokens: Set<String> = ["ktv", "bgm", "inst", "mr"]

    /// 候選標題含無人聲關鍵詞且原曲不含時回傳 -80，否則 0。
    /// 供 B 站換源、網易雲/Spotify 匹配、本地備援共用。
    static func accompanimentPenalty(candidateText: String, originalTitle: String) -> Int {
        let candidateCompact = compactText(candidateText)
        let originalCompact = compactText(originalTitle)
        for keyword in accompanimentKeywords {
            let key = compactText(keyword)
            if candidateCompact.contains(key), !originalCompact.contains(key) {
                return -80
            }
        }
        let candidateTokens = Set(normalizeText(candidateText).split(separator: " ").map(String.init))
        let originalTokens = Set(normalizeText(originalTitle).split(separator: " ").map(String.init))
        if !candidateTokens.intersection(accompanimentTokens)
            .subtracting(originalTokens).isEmpty {
            return -80
        }
        return 0
    }

    private static func durationSimilarityScore(originalDurationMs: Int, candidateDurationSec: Int) -> Int {
        if originalDurationMs <= 0 || candidateDurationSec <= 0 { return 0 }
        let candidateDurationMs = Int64(candidateDurationSec) * 1000
        let diffMs = abs(candidateDurationMs - Int64(originalDurationMs))
        if diffMs <= 8_000 { return 30 }
        if diffMs <= 20_000 { return 22 }
        if diffMs <= 45_000 { return 12 }
        if candidateDurationMs > Int64(originalDurationMs) * 2 { return -15 }
        return 0
    }

    /// 原版 normalizeAutoSourceText：小寫，非字母數字替換為空格，壓縮空白。
    static func normalizeText(_ value: String) -> String {
        let lowered = value.lowercased()
        let space = Unicode.Scalar(UInt8(32))
        var out = String.UnicodeScalarView()
        var lastSpace = true
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.append(scalar)
                lastSpace = false
            } else if !lastSpace {
                out.append(space)
                lastSpace = true
            }
        }
        var result = String(out).trimmingCharacters(in: .whitespaces)
        while result.contains("  ") { result = result.replacingOccurrences(of: "  ", with: " ") }
        return result
    }

    private static func compactText(_ value: String) -> String {
        normalizeText(value).replacingOccurrences(of: " ", with: "")
    }

    private static func containsText(_ normalizedText: String, _ rawNeedle: String) -> Bool {
        let needle = compactText(rawNeedle)
        if needle.count < 2 { return false }
        return normalizedText.replacingOccurrences(of: " ", with: "").contains(needle)
    }

    private static func tokenOverlapScore(_ normalizedText: String, _ rawNeedle: String) -> Int {
        let tokens = normalizeText(rawNeedle).split(separator: " ").map(String.init).filter { $0.count >= 2 }
        if tokens.isEmpty { return 0 }
        let hits = tokens.filter { normalizedText.contains($0) }.count
        if hits == tokens.count { return 35 }
        if hits > 0 { return 18 }
        return 0
    }

    // MARK: - B 站候選篩選
    struct PageMatch {
        let page: BilibiliAPI.VideoPageInfo
        let score: Int
    }

    /// 原版 selectNeteaseAutoBiliCandidate + selectNeteaseAutoBiliPage：
    /// 候選得分（搜尋結果的標題/UP 主/時長）加上分 P 得分（`分P標題 影片標題` / UP 主 / 分 P 時長），取得分最高的分 P。
    static func selectPage(track: Track,
                           candidate: BiliVideo,
                           videoTitle: String,
                           ownerName: String,
                           pages: [BilibiliAPI.VideoPageInfo]) -> PageMatch? {
        let candidateScore = score(track: track, title: candidate.name, author: candidate.author,
                                   durationSec: candidate.durationSeconds ?? 0)
        var best: PageMatch?
        for page in pages where !page.cid.isEmpty {
            let pageScore = score(track: track,
                                  title: "\(page.part) \(videoTitle)",
                                  author: ownerName,
                                  durationSec: page.durationSec)
            let total = candidateScore + pageScore
            if best == nil || total > best!.score {
                best = PageMatch(page: page, score: total)
            }
        }
        return best
    }

    /// 對搜尋結果按候選得分降序排序並取前 N 個。
    static func rankCandidates(_ candidates: [BiliVideo], for track: Track) -> [BiliVideo] {
        candidates
            .map { (video: $0, score: score(track: track, title: $0.name, author: $0.author,
                                             durationSec: $0.durationSeconds ?? 0)) }
            .sorted { $0.score > $1.score }
            .prefix(searchLimit)
            .map { $0.video }
    }

    // MARK: - 本地曲庫匹配（原版 selectNeteaseLocalFallbackCandidates）
    /// 僅當時長均有效且相差 ≤ 8 秒才算匹配；標題必須一致（iOS 本地檔名可能帶歌手字首，放寬為包含歌名），
    /// 指定歌手時必須出現在檔名中；結果按時長接近程度排序。
    static func selectLocalFallbackCandidates(track: Track, localTracks: [Track]) -> [Track] {
        let targetDuration = track.durationMs ?? 0
        guard targetDuration > 0 else { return [] }
        let targetTitle = compactText(track.name)
        guard !targetTitle.isEmpty else { return [] }
        let targetArtist = compactText(track.artist)
        let artists = track.artist
            .split(whereSeparator: { "/、,&，".contains($0) })
            .map { compactText(String($0)) }
            .filter { !$0.isEmpty }

        let matched = localTracks.filter { candidate in
            guard candidate.channelId == SourceRegistry.localId else { return false }
            let localDuration = candidate.durationMs ?? 0
            guard localDuration > 0 else { return false }
            if abs(localDuration - targetDuration) > localDurationToleranceMs { return false }
            let localTitle = compactText(candidate.name)
            guard !localTitle.isEmpty else { return false }
            // 本地伴奏/純音樂檔案不能冒充原曲備援（原曲本身是伴奏除外）
            guard accompanimentPenalty(candidateText: candidate.name,
                                       originalTitle: track.name) == 0 else { return false }
            let titleOK = localTitle == targetTitle || localTitle.contains(targetTitle)
            guard titleOK else { return false }
            if targetArtist.isEmpty { return true }
            // 檔名包含歌手，或任一分隔後的歌手名命中
            if localTitle.contains(targetArtist) { return true }
            return artists.contains(where: { localTitle.contains($0) })
        }
        return matched.sorted { a, b in
            abs((a.durationMs ?? 0) - targetDuration) < abs((b.durationMs ?? 0) - targetDuration)
        }
    }
}
