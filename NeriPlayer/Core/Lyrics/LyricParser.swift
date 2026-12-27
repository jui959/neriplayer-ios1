import Foundation

/// 逐字（音節）時間軸：YRC / TTML 逐字資料統一轉成這個模型，
/// 卡拉 OK 渲染只認它，不需要知道來源格式。
struct LyricWord: Equatable, Sendable {
    let text: String
    let startMs: Int64
    let endMs: Int64
}

/// A single lyric line with timing.
struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let timeMs: Int64
    let text: String
    let translation: String?
    /// 逐字時間軸（YRC / TTML 才有）；空陣列 = 只有整行時間，退回整行高亮。
    var words: [LyricWord] = []
    /// 行結束時間（YRC 行首 duration / TTML end）；nil 時以逐字或下一行推估。
    var endTimeMs: Int64? = nil

    var hasWordTiming: Bool { !words.isEmpty }
}

/// Parses LRC (line-synced), YRC and TTML (Karaoke word-synced) lyrics.
/// YRC / TTML 逐字時間保留在 `LyricLine.words` 供卡拉 OK 渲染；
/// 沒有逐字資料的行 `words` 為空，UI 退回整行高亮。
enum LyricParser {

    // MARK: - LRC
    static func parseLRC(_ lrc: String?, translated: String? = nil) -> [LyricLine] {
        guard let lrc, !lrc.isEmpty else { return [] }
        let translations = parseLRCTimeMap(translated ?? "")
        var lines: [LyricLine] = []

        for rawLine in lrc.split(separator: "\n") {
            // 一行可能帶多個時間標籤：[00:10.00][00:20.00]同一句
            var rest = String(rawLine).trimmingCharacters(in: .whitespaces)
            var times: [Int64] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                guard let timeMs = parseTimeTag(tag) else { break }
                times.append(timeMs)
                rest = String(rest[rest.index(after: close)...])
            }
            let text = rest.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            for timeMs in times {
                lines.append(LyricLine(timeMs: timeMs, text: text, translation: translations[timeMs]))
            }
        }
        return lines.sorted { $0.timeMs < $1.timeMs }
    }

    private static func parseLRCTimeMap(_ lrc: String) -> [Int64: String] {
        var map: [Int64: String] = [:]
        for rawLine in lrc.split(separator: "\n") {
            let line = String(rawLine)
            guard let close = line.firstIndex(of: "]"), line.first == "[" else { continue }
            let timeTag = String(line[line.index(after: line.startIndex)..<close])
            guard let timeMs = parseTimeTag(timeTag) else { continue }
            let text = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { map[timeMs] = text }
        }
        return map
    }

    // MARK: - Auto (TTML / YRC / LRC)
    /// 對齊 upstream parseNeteaseLyricsAuto：先認 TTML，再認 YRC，其餘當 LRC。
    /// 本地內嵌歌詞與網易雲 lrc 欄位偶爾會塞 TTML，統一走這裡才不會整段空白。
    static func parseAuto(_ content: String?, translated: String? = nil) -> [LyricLine] {
        guard let content, !content.isEmpty else { return [] }
        if TTMLLyricParser.isTTML(content) {
            let lines = TTMLLyricParser.parse(content)
            if !lines.isEmpty { return lines }
        }
        if isYRC(content) {
            let lines = parseYRC(content, translated: translated)
            if !lines.isEmpty { return lines }
        }
        return parseLRC(content, translated: translated)
    }

    /// 對齊 upstream isNeteaseYrc：`[start,duration](wordStart,...`。
    static func isYRC(_ content: String) -> Bool {
        content.range(of: #"\[\d+,\s*\d+\]\(\d+,"#, options: .regularExpression) != nil
    }

    // MARK: - YRC (word-synced)
    /// 真實 YRC：`[lineStartMs,lineDurationMs](wordStartMs,wordDurationMs,flag)字(...)字`
    /// 字在括號「外面」，逐字時間保留到 `words` 供卡拉 OK 渲染。
    /// `translated` 為 LRC 格式翻譯，依時間就近併回各行（舊版用 YRC 時翻譯整段遺失）。
    static func parseYRC(_ yrc: String?, translated: String? = nil) -> [LyricLine] {
        guard let yrc, !yrc.isEmpty else { return [] }
        var lines: [LyricLine] = []
        for rawLine in yrc.split(separator: "\n") {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let tag = String(line[line.index(after: line.startIndex)..<close])
            // 真實 YRC 行首是 [startMs,durationMs]；舊寫法假設 [t:ms]，
            // 導致每一行都被 guard 濾掉、YRC 永遠解析出 0 行。
            let tagParts = tag.split(separator: ",")
            let startPart = tag.hasPrefix("t:")
                ? String(tag.dropFirst(2))
                : String(tagParts.first ?? "")
            guard let timeMs = Int64(startPart.trimmingCharacters(in: .whitespaces)) else { continue }
            let lineDurationMs = tagParts.count >= 2
                ? Int64(tagParts[1].trimmingCharacters(in: .whitespaces))
                : nil
            let body = String(line[line.index(after: close)...])
            let words = parseYRCWords(body)
            let text = words.isEmpty
                ? stripYRCMarkup(body).trimmingCharacters(in: .whitespaces)
                : words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            lines.append(LyricLine(
                timeMs: timeMs,
                text: text,
                translation: nil,
                words: words,
                endTimeMs: lineDurationMs.map { timeMs + max(0, $0) }
                    ?? words.last?.endMs
            ))
        }
        let sorted = lines.sorted { $0.timeMs < $1.timeMs }
        return mergeTranslations(into: sorted, translated: translated)
    }

    /// 掃描 `(startMs,durationMs,flag)` 標記，標記後的文字（到下一個標記前）
    /// 就是該逐欄位。文字可含括號（如 "Hello (world)"），只認純數字標記。
    private static func parseYRCWords(_ body: String) -> [LyricWord] {
        var markers: [(startMs: Int64, durationMs: Int64, textStart: String.Index, markerStart: String.Index)] = []
        var i = body.startIndex
        while i < body.endIndex {
            if body[i] == "(", let close = body[i...].firstIndex(of: ")") {
                let content = String(body[body.index(after: i)..<close])
                let parts = content.split(separator: ",")
                if parts.count >= 2,
                   let startMs = Int64(parts[0].trimmingCharacters(in: .whitespaces)),
                   let durationMs = Int64(parts[1].trimmingCharacters(in: .whitespaces)),
                   parts.allSatisfy({ Int64($0.trimmingCharacters(in: .whitespaces)) != nil }) {
                    markers.append((startMs, durationMs, body.index(after: close), i))
                    i = body.index(after: close)
                    continue
                }
            }
            i = body.index(after: i)
        }
        guard !markers.isEmpty else { return [] }
        var words: [LyricWord] = []
        for (index, marker) in markers.enumerated() {
            let textEnd = index + 1 < markers.count ? markers[index + 1].markerStart : body.endIndex
            let text = String(body[marker.textStart..<textEnd])
            guard !text.isEmpty else { continue }
            words.append(LyricWord(
                text: text,
                startMs: marker.startMs,
                endMs: marker.startMs + max(0, marker.durationMs)
            ))
        }
        return words
    }

    /// 把 LRC 翻譯依時間併回逐字行：YRC 行首與翻譯 LRC 時間常差幾百毫秒，
    /// 取 ±800ms 內最近且未用過的一條；完全對不上就不硬塞，避免錯行。
    private static func mergeTranslations(into lines: [LyricLine],
                                          translated: String?) -> [LyricLine] {
        guard let translated, !translated.isEmpty, !lines.isEmpty else { return lines }
        let map = parseLRCTimeMap(translated)
        guard !map.isEmpty else { return lines }
        let sortedTimes = map.keys.sorted()
        var used = Set<Int64>()
        return lines.map { line in
            var best: Int64?
            var bestDiff = Int64.max
            for t in sortedTimes where !used.contains(t) {
                let diff = abs(t - line.timeMs)
                if diff < bestDiff {
                    bestDiff = diff
                    best = t
                }
                if t > line.timeMs + 800 { break }
            }
            guard let best, bestDiff <= 800, let text = map[best] else { return line }
            used.insert(best)
            // translation 是 let，改以重建方式併入（id 會換新，僅在解析期發生）
            return LyricLine(timeMs: line.timeMs, text: line.text, translation: text,
                             words: line.words, endTimeMs: line.endTimeMs)
        }
    }

    private static func stripYRCMarkup(_ body: String) -> String {
        // 真實 YRC 逐字格式：(startMs,durationMs,flag)字(startMs,...)字
        // 字在括號「外面」；舊寫法取括號內第一段（起始時間數字）當歌詞文字。
        var result = ""
        var i = body.startIndex
        while i < body.endIndex {
            let ch = body[i]
            if ch == "(" {
                if let close = body[i...].firstIndex(of: ")") {
                    let content = String(body[body.index(after: i)..<close])
                    let parts = content.split(separator: ",")
                    // 括號內是純數字時間引數時整段跳過；否則視為舊格式 (字,offset,duration)
                    let isTiming = parts.count >= 2 && parts.allSatisfy {
                        Int64($0.trimmingCharacters(in: .whitespaces)) != nil
                    }
                    if !isTiming, let first = parts.first {
                        result += String(first)
                    }
                    i = body.index(after: close)
                    continue
                }
            }
            result.append(ch)
            i = body.index(after: i)
        }
        return result
    }

    // MARK: - Time tag
    /// Supports [mm:ss.xx], [mm:ss:xx], [mm:ss].
    private static func parseTimeTag(_ tag: String) -> Int64? {
        // 支援 [mm:ss.xx]、[mm:ss.xxx]、[mm:ss:xx]、[mm:ss]
        // 小數位數決定倍率：2 位是百分之一秒（×10）、3 位是毫秒（×1）。
        // 舊寫法一律 ×10，網易雲常見的 [00:28.950] 會被算成 +9.5 秒，
        // 整首歌詞時間軸系統性延後、高亮對不上。
        let normalized = tag.trimmingCharacters(in: .whitespaces)
        let mainParts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard mainParts.count >= 2,
              let minutes = Int64(mainParts[0]) else { return nil }
        var seconds: Int64 = 0
        var fractionMs: Int64 = 0
        if mainParts.count >= 3 {
            // [mm:ss:xx]：第三段是百分之一秒
            guard let sec = Int64(mainParts[1]), let frac = Int64(mainParts[2]) else { return nil }
            seconds = sec
            fractionMs = mainParts[2].count >= 3 ? frac : frac * 10
        } else {
            let secParts = mainParts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard let sec = Int64(secParts[0]) else { return nil }
            seconds = sec
            if secParts.count >= 2, let frac = Int64(secParts[1]) {
                switch secParts[1].count {
                case 1: fractionMs = frac * 100
                case 2: fractionMs = frac * 10
                default: fractionMs = frac
                }
            }
        }
        return (minutes * 60 + seconds) * 1000 + fractionMs
    }

    // MARK: - 正規化與來源選擇

    /// 歌詞行正規化：排序、去掉完全重複行（同時間同文字，常見於
    /// 台語歌的羅馬拼音/翻譯重複行造成高亮跳行）、逐字時間排序與夾限。
    /// 逐字資料異常的行（字數過多或單行跨度 >30 秒，多半是整段歌詞
    /// 被塞進一行）退回整行高亮，避免卡拉 OK 渲染每幀重組超長
    /// AttributedString 造成卡頓/卡住。
    static func normalized(_ lines: [LyricLine]) -> [LyricLine] {
        var seen: Set<String> = []
        var result: [LyricLine] = []
        for line in lines.sorted(by: { $0.timeMs < $1.timeMs }) {
            let key = "\(line.timeMs)|\(line.text)"
            guard seen.insert(key).inserted else { continue }
            var words = line.words
                .filter { !$0.text.isEmpty }
                .map { LyricWord(text: $0.text, startMs: $0.startMs,
                                 endMs: max($0.endMs, $0.startMs)) }
                .sorted { $0.startMs < $1.startMs }
            let spanMs = (words.last?.endMs ?? line.timeMs) - line.timeMs
            if words.count > 80 || spanMs > 30_000 {
                words = []
            }
            result.append(LyricLine(timeMs: line.timeMs, text: line.text,
                                    translation: line.translation,
                                    words: words, endTimeMs: line.endTimeMs))
        }
        return result
    }

    /// 在逐字 YRC 與整行 LRC 之間選較完整的一份：台語歌等曲目在網易雲
    /// 常只有稀疏/自動產生的 YRC（行數遠少於 LRC），硬用 YRC 會讓
    /// 高亮長時間卡在同一行；LRC 行數明顯較多時改用 LRC。
    static func choose(yrc: [LyricLine], lrc: [LyricLine]) -> [LyricLine] {
        if yrc.isEmpty { return normalized(lrc) }
        if lrc.count > max(yrc.count * 2, yrc.count + 10) {
            return normalized(lrc)
        }
        return normalized(yrc)
    }

    // MARK: - Active line lookup
    static func activeIndex(for positionMs: Int64, in lines: [LyricLine]) -> Int? {
        guard !lines.isEmpty else { return nil }
        var low = 0, high = lines.count - 1, answer: Int?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].timeMs <= positionMs {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }
}
