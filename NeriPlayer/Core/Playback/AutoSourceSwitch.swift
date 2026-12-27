import Foundation

/// 網易雲無法播放時的替代音源匹配規則。
/// 2026-12-27 使用者明確要求「換源要跟原曲一模一樣」：鋼琴版 / 翻唱 /
/// 伴奏 / Live / Remix 等變體版一律硬拒絕，歌手必須命中，時長必須接近；
/// 找不到原曲就失敗，不拿別的版本冒充。查詢與本地備援概念沿用原版
/// NeriPlayer（PlayerManagerNeteaseAutoSourceSwitch / LocalFallback），
/// 但接受門檻比原版嚴格，不再只靠歌名 + 時長就接受。
enum AutoSourceSwitch {

    /// 每個查詢最多取評分最高的 6 個候選（只保留通過原曲硬門檻者）
    static let searchLimit = 6
    /// B 站候選接受門檻：歌名命中 55 + 歌手命中 25 已達 80；
    /// 變體版 / 歌手未命中 / 時長差太多的候選直接回傳 rejectedScore。
    static let minAcceptScore = 80
    /// 硬拒絕分數：任何總分計算都救不回來。
    static let rejectedScore = -1000
    /// B 站影片常帶片頭 / 片尾空白，時長容差放寬到 15 秒（網易雲對網易雲
    /// 仍是 8 秒，見 AppCoordinator 匹配）；超過視為不同版本。
    static let biliDurationToleranceSec = 15
    /// 原版 NETEASE_AUTO_SOURCE_FALLBACK_LIMIT：除主候選外最多保留 2 個備用候選
    static let fallbackLimit = 2
    /// 原版 SONG_URL_RESOLUTION_RETRY_COUNT：瞬時失敗最多重試 5 次
    static let transientRetryCount = 5
    /// 原版 MAX_CONSECUTIVE_FAILURES：連續播放失敗上限
    static let maxConsecutiveFailures = 10
    /// 原版 NETEASE_LOCAL_FALLBACK_DURATION_TOLERANCE_MS：本地匹配時長容差 8 秒
    static let localDurationToleranceMs = 8_000

    // MARK: - 查詢與時長篩選

    /// B 站查詢組：`歌名 歌手`、`歌手 歌名`、`歌名`，再加簡體變體
    /// （B 站標題多簡體，繁體查詢雖能搜到但排序較差、冷門歌容易被擠出
    /// 第一頁）與歌手別名變體（EggPlantEgg → 茄子蛋、Jay Chou → 周杰倫）。
    /// 去重並規範化空白。
    static func buildQueries(for track: Track) -> [String] {
        let title = coreTitle(track.name)
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstArtist = artistNames(track.artist).first ?? artist
        var raws = ["\(title) \(firstArtist)", "\(firstArtist) \(title)", title]
        for alias in artistAliases(for: firstArtist) where alias != firstArtist {
            raws.append("\(title) \(alias)")
        }
        raws.append(simplified("\(title) \(firstArtist)"))
        raws.append(simplified(title))
        var out: [String] = []
        for raw in raws {
            let normalized = normalizeQuery(raw)
            if !normalized.isEmpty && !out.contains(normalized) {
                out.append(normalized)
            }
        }
        return out
    }

    /// 繁→簡（B 站查詢用）。
    static func simplified(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, "Hant-Hans" as CFString, false)
        return mutable as String
    }

    /// 核心歌名：去掉 feat. 之後、括號段（英文副標 / 版本字尾）與
    /// 「 - 版本」尾段。Spotify 歌名常帶 (Sunny Day) 之類後綴，
    /// B 站標題不會有，整串包含比對必然落空。
    static func coreTitle(_ title: String) -> String {
        var result = title.trimmingCharacters(in: .whitespaces)
        for marker in [" feat.", " feat ", " ft.", " ft ", " featuring "] {
            if let range = result.range(of: marker, options: .caseInsensitive) {
                result = String(result[..<range.lowerBound])
                break
            }
        }
        if let regex = try? NSRegularExpression(
            pattern: "\\s*[\\(\\[\\{（【][^\\)\\]\\}）】]*[\\)\\]\\}）】]") {
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: " ")
        }
        let versionKeywords = ["live", "remix", "version", "remaster", "acoustic",
                               "instrumental", "demo", "piano", "cover", "現場", "现场",
                               "伴奏", "純音樂", "纯音乐", "鋼琴", "钢琴", "翻唱"]
        for separator in [" - ", " – ", " — "] {
            if let range = result.range(of: separator, options: .backwards) {
                let suffix = result[range.upperBound...].lowercased()
                if versionKeywords.contains(where: { suffix.contains($0) }) {
                    result = String(result[..<range.lowerBound])
                }
                break
            }
        }
        result = result.trimmingCharacters(in: CharacterSet.whitespaces
            .union(CharacterSet(charactersIn: "-–—·•")))
        return result.isEmpty ? title : result
    }

    /// 歌手欄位拆名（含 × 合作格式與 feat.）。
    static func artistNames(_ artist: String) -> [String] {
        let separators = CharacterSet(charactersIn: "/／、,&，|·•×✕")
        return artist.components(separatedBy: separators).flatMap { part -> [String] in
            var names = [part]
            for marker in [" feat.", " feat ", " ft.", " ft ", " featuring "] {
                names = names.flatMap { name -> [String] in
                    guard let range = name.range(of: marker, options: .caseInsensitive)
                    else { return [name] }
                    return [String(name[..<range.lowerBound]),
                            String(name[range.upperBound...])]
                }
            }
            return names
        }
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    }

    /// 常見歌手英文名 ↔ 中文名對照（Spotify 多英文名、B 站標題多中文名，
    /// 不對照就永遠歌手未命中）。只收錄確定的一一對應，不做模糊猜測。
    private static let artistAliasPairs: [(String, String)] = [
        ("EggPlantEgg", "茄子蛋"), ("Jay Chou", "周杰倫"),
        ("Jolin Tsai", "蔡依林"), ("JJ Lin", "林俊傑"),
        ("Hebe Tien", "田馥甄"), ("Mayday", "五月天"),
        ("G.E.M.", "鄧紫棋"), ("Jody Chiang", "江蕙"),
        ("A-mei", "張惠妹"), ("Eason Chan", "陳奕迅"),
        ("Khalil Fong", "方大同"), ("David Tao", "陶喆"),
        ("Yoga Lin", "林宥嘉"), ("Eric Chou", "周興哲"),
        ("Fish Leong", "梁靜茹"), ("Stefanie Sun", "孫燕姿"),
        ("Angela Chang", "張韶涵"), ("Cyndi Wang", "王心凌"),
        ("Kenshi Yonezu", "米津玄師"),
    ]

    /// 回傳某歌手名的所有已知寫法（含自己）。
    static func artistAliases(for name: String) -> [String] {
        let key = compactText(name)
        var out = [name]
        for (en, zh) in artistAliasPairs {
            if compactText(en) == key, !out.contains(zh) { out.append(zh) }
            if compactText(zh) == key, !out.contains(en) { out.append(en) }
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

    /// B 站候選評分（原曲硬門檻版）：
    /// - 標題必須包含完整歌名、標題或 UP 主必須包含歌手，缺一直接拒絕
    ///   （舊版歌名 55 + 時長 30 = 85，歌手沒命中也能過 70 門檻，
    ///   翻唱 / 鋼琴版就這樣被選中）；
    /// - 變體版關鍵詞（鋼琴 / 翻唱 / 伴奏 / Live / Remix…）與原曲不一致
    ///   直接拒絕；
    /// - 時長差 > 15 秒直接拒絕（B 站片頭片尾容差，見常數說明）。
    /// - Parameter extraText: 搜尋結果的簡介 + 標籤。歌手只出現在簡介/標籤
    ///   （標題只有歌名、UP 主是搬運帳號）時靠它驗證歌手，否則原曲被誤殺。
    static func score(track: Track, title: String, author: String, durationSec: Int,
                      extraText: String = "") -> Int {
        if isVariantMismatch(candidateText: "\(title) \(author)",
                             originalTitle: track.name) {
            return rejectedScore
        }
        let normalizedTitle = normalizeText(title)
        let normalizedAuthor = normalizeText(author)
        let normalizedExtra = normalizeText(extraText)
        let core = coreTitle(track.name)
        let titleHit = containsText(normalizedTitle, track.name)
            || containsText(normalizedTitle, core)
        let names = artistNames(track.artist).flatMap { artistAliases(for: $0) }
        let artistHit = names.contains {
            containsText(normalizedTitle, $0) || containsText(normalizedAuthor, $0)
                || containsText(normalizedExtra, $0)
        }
        guard titleHit, artistHit else { return rejectedScore }
        var score = 55 + 25
        if let durationMs = track.durationMs, durationMs > 0, durationSec > 0 {
            let diffSec = durationSec - durationMs / 1000
            if abs(diffSec) > biliDurationToleranceSec {
                // 官方 MV 常比專輯版長 30–120 秒（劇情前後段，如
                // 閣愛你一擺 MV 308s vs 專輯 278s、浪流連 MV 375s vs
                // 253s）：標題明示 MV 且較長時降級接受，排在時長吻合的
                // 音訊上傳之後；較短（剪輯版）仍拒絕。
                let compactTitle = compactText(title)
                let isMV = compactTitle.contains("mv")
                    || compactTitle.contains("musicvideo")
                    || compactTitle.contains("官方版")
                guard diffSec > 0, diffSec <= 180, isMV else {
                    return rejectedScore
                }
                score = 85
            } else {
                score += durationSimilarityScore(originalDurationMs: durationMs,
                                                 candidateDurationSec: durationSec)
            }
        }
        // 鼓譜/動態譜/教學/歌詞詳解類影片音訊多半是原曲，但也可能是
        // 跟打/講解混音：不硬拒絕，降級排在乾淨的原曲上傳之後。
        let deprioritized = ["鼓譜", "鼓谱", "動態譜", "动态谱", "樂譜", "乐谱",
                             "吉他譜", "吉他谱", "貝斯譜", "贝斯谱", "鋼琴譜", "钢琴谱",
                             "教學", "教学", "示範", "示范", "教程", "詳解", "详解",
                             "羅馬音", "罗马音", "拼音歌詞", "拼音歌词", "跟唱", "練唱", "练唱",
                             "混剪", "剪輯", "剪辑", "合唱"]
        if deprioritized.contains(where: { compactText(title).contains(compactText($0)) }) {
            score -= 12
        }
        return score
    }

    // MARK: - 變體版硬拒絕

    /// 變體版本關鍵詞分組（簡繁/英日韓常見寫法）。同一組視為同一種變體：
    /// 原曲標題含某組、候選不含 → 不是同一版；候選含、原曲不含 → 也不是。
    /// 例：原曲是 Live 版，候選必須也是 Live；原曲是錄音室版，
    /// 鋼琴版 / 翻唱 / 伴奏候選一律拒絕。Remaster 不列入（同一錄音）。
    private static let variantKeywordGroups: [[String]] = [
        ["鋼琴", "钢琴", "piano"],
        ["吉他", "guitar"],
        ["小提琴", "violin"],
        ["大提琴", "cello"],
        ["薩克斯", "萨克斯", "saxophone"],
        ["長笛", "长笛", "flute"],
        ["二胡"],
        ["古箏", "古筝"],
        ["演奏版", "演奏", "純享", "纯享"],
        ["翻唱", "cover"],
        ["acoustic", "unplugged", "不插電", "不插电"],
        ["live", "現場", "现场", "演唱會", "演唱会", "音樂節", "音乐节",
         "開唱", "开唱", "巡演", "巡迴", "巡回", "大合唱", "同台", "生唱",
         "直播", "concert"],
        ["remix", "混音", "dj版"],
        ["spedup", "加速版"],
        ["slowed", "慢速版", "變速", "变速"],
        ["nightcore"],
        ["medley", "串燒", "串烧"],
        ["demo"],
        ["ringtone", "鈴聲", "铃声"],
        ["八音盒", "音樂盒", "音乐盒", "musicbox"],
        ["伴奏", "純音樂", "纯音乐", "無人聲", "无人声", "去人聲", "去人声",
         "消音版", "背景音樂", "背景音乐", "伴奏帶", "伴奏带",
         "instrumental", "offvocal", "karaoke", "minusone", "backingtrack",
         "カラオケ", "노래방", "卡拉ok", "mr版", "inst版"],
        ["改編版", "改编版", "編曲版", "编曲版"],
        ["合唱版", "choir"],
        ["填詞", "填词", "普通話版", "普通话版", "國語版", "国语版", "全明星"],
        ["交響", "交响", "symphony", "orchestra", "管弦"],
        ["童聲", "童声", "兒童版", "儿童版"],
        ["弦樂", "弦乐", "管樂", "管乐", "爵士版", "jazz version", "女聲版", "女声版", "女生版", "男聲版", "男声版", "男生版", "電音版", "电音版"],
        ["lofi"],
        ["8d"],
    ]
    /// 需以完整 token 命中才算的英文短關鍵詞，避免 alive / discover /
    /// instant 之類正常標題被 live / cover / inst 誤傷。
    private static let variantTokens: Set<String> = [
        "piano", "guitar", "violin", "cello", "saxophone", "flute",
        "cover", "acoustic", "unplugged", "live", "concert", "remix",
        "nightcore", "medley", "demo", "ringtone", "musicbox",
        "instrumental", "offvocal", "karaoke", "minusone", "backingtrack",
        "choir", "symphony", "orchestra", "ktv", "bgm", "inst", "mr", "dj"
    ]

    /// 英文關鍵詞邊界檢查：出現位置前後不能是英文字母。
    /// 「Live現場」「cover版」要命中（舊版 token 比對漏掉黏著中文的
    /// Live，現場版因此被當原曲選中），「alive / discover」不能誤傷。
    private static func containsBounded(_ compact: String, _ key: String) -> Bool {
        let chars = Array(compact)
        let needle = Array(key)
        guard !needle.isEmpty, chars.count >= needle.count else { return false }
        for start in 0...(chars.count - needle.count) {
            guard Array(chars[start..<(start + needle.count)]) == needle else { continue }
            let beforeOK = start == 0 || !chars[start - 1].isLetter
                || chars[start - 1].unicodeScalars.allSatisfy { $0.value > 127 }
            let end = start + needle.count
            let afterOK = end == chars.count || !chars[end].isLetter
                || chars[end].unicodeScalars.allSatisfy { $0.value > 127 }
            if beforeOK && afterOK { return true }
        }
        return false
    }

    private static func variantGroups(in text: String) -> Set<Int> {
        let compact = compactText(text)
        let tokens = Set(normalizeText(text).split(separator: " ").map(String.init))
        var hit = Set<Int>()
        for (index, group) in variantKeywordGroups.enumerated() {
            for keyword in group {
                let key = compactText(keyword)
                if variantTokens.contains(key) {
                    if tokens.contains(key) || containsBounded(compact, key) {
                        hit.insert(index)
                        break
                    }
                } else if compact.contains(key) {
                    hit.insert(index)
                    break
                }
            }
        }
        // 短 token（ktv / bgm / inst / mr / dj）不在分組表內，併入伴奏組
        if !tokens.intersection(["ktv", "bgm", "inst", "mr"]).isEmpty {
            if let idx = variantKeywordGroups.firstIndex(where: { $0.contains("伴奏") }) {
                hit.insert(idx)
            }
        }
        if tokens.contains("dj"),
           let idx = variantKeywordGroups.firstIndex(where: { $0.contains("remix") }) {
            hit.insert(idx)
        }
        return hit
    }

    /// 候選與原曲的變體版本不一致（多一種或少一種）即回傳 true，硬拒絕。
    /// 供 B 站換源、網易雲 / Spotify 匹配、本地備援共用。
    static func isVariantMismatch(candidateText: String, originalTitle: String) -> Bool {
        variantGroups(in: candidateText) != variantGroups(in: originalTitle)
    }

    /// 相容舊呼叫點：變體不一致回傳硬拒絕分數，否則 0。
    static func accompanimentPenalty(candidateText: String, originalTitle: String) -> Int {
        isVariantMismatch(candidateText: candidateText, originalTitle: originalTitle)
            ? rejectedScore : 0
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

    /// 正規化：簡體→繁體、全形→半形、去重音，再小寫、非字母數字替換為
    /// 空格。簡繁統一後，繁體歌名才能命中簡體 B 站標題（舊版沒轉換，
    /// 歌手/歌名用字不同時命中率靠運氣）。
    static func normalizeText(_ value: String) -> String {
        var converted = value
        for transform in ["Hans-Hant", "Fullwidth-Halfwidth", "Latin-ASCII"] {
            let mutable = NSMutableString(string: converted)
            CFStringTransform(mutable, nil, transform as CFString, false)
            converted = mutable as String
        }
        // 同音/異體字統一（兩邊都套用，不影響其他歌名區分）：
        // 閣愛妳一擺 = 閣愛你一擺、閣愛你ㄧ擺、擱愛你一擺都是同一首。
        converted = converted
            .replacingOccurrences(of: "妳", with: "你")
            .replacingOccurrences(of: "ㄧ", with: "一")
            .replacingOccurrences(of: "擱", with: "閣")
        let lowered = converted.lowercased()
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


    // MARK: - B 站候選篩選
    struct PageMatch {
        let page: BilibiliAPI.VideoPageInfo
        let score: Int
    }

    /// 選分 P：以「分 P 標題 + 影片標題 / UP 主 / 分 P 時長」套原曲硬門檻
    /// 評分，取最高分者。舊版把候選分 + 分 P 分相加，兩邊各靠歌名 + 時長
    /// 就能湊過門檻；現在任一分 P 本身必須通過硬門檻。
    /// 多 P 合輯時，分 P 標題若是別首歌名（非 P1 之類通用標題且不含歌名）
    /// 直接跳過，避免合輯裡播到別首還顯示原曲。
    static func selectPage(track: Track,
                           candidate: BiliVideo,
                           videoTitle: String,
                           ownerName: String,
                           pages: [BilibiliAPI.VideoPageInfo]) -> PageMatch? {
        var best: PageMatch?
        for page in pages where !page.cid.isEmpty {
            if pages.count > 1 {
                let part = page.part.trimmingCharacters(in: .whitespaces)
                let genericPart = part.isEmpty
                    || part.range(of: #"^(p|part|第)?\s*\d+\s*(p|集|首)?$"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil
                if !genericPart,
                   !containsText(normalizeText(part), track.name),
                   !containsText(normalizeText(part), coreTitle(track.name)) {
                    continue
                }
            }
            let pageScore = score(track: track,
                                  title: "\(page.part) \(videoTitle)",
                                  author: ownerName,
                                  durationSec: page.durationSec,
                                  extraText: "\(candidate.description ?? "") \(candidate.tags ?? "")")
            if pageScore >= minAcceptScore,
               best == nil || pageScore > best!.score {
                best = PageMatch(page: page, score: pageScore)
            }
        }
        return best
    }

    /// 對搜尋結果按候選得分降序排序，只保留通過原曲硬門檻者，取前 N 個。
    /// 同分時播放量高者優先（官方 MV / 熱門原曲上傳通常播放量最高，
    /// 避免同分時選到冷門搬運或鼓譜影片）。
    static func rankCandidates(_ candidates: [BiliVideo], for track: Track) -> [BiliVideo] {
        candidates
            .map { (video: $0, score: score(track: track, title: $0.name, author: $0.author,
                                             durationSec: $0.durationSeconds ?? 0,
                                             extraText: "\($0.description ?? "") \($0.tags ?? "")")) }
            .filter { $0.score >= minAcceptScore }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return ($0.video.playCount ?? 0) > ($1.video.playCount ?? 0)
            }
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
            // 本地變體版檔案（鋼琴/翻唱/伴奏…）不能冒充原曲備援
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
