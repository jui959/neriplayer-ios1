import Foundation

/// A single lyric line with timing.
struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let timeMs: Int64
    let text: String
    let translation: String?
}

/// Parses LRC (line-synced) and YRC (Karaoke word-synced) lyrics.
/// For YRC we fall back to line timing with rich text preserved; full per-word
/// karaoke animation is a stretch goal — line highlighting works reliably.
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

    // MARK: - YRC (word-synced)
    /// YRC format: [t:ms,duration](char)(char,t)...  We extract the line start
    /// time and plain text. Each character keeps its own timing in `words` for
    /// future per-word highlighting; currently line-level highlight is used.
    static func parseYRC(_ yrc: String?) -> [LyricLine] {
        guard let yrc, !yrc.isEmpty else { return [] }
        var lines: [LyricLine] = []
        for rawLine in yrc.split(separator: "\n") {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let tag = String(line[line.index(after: line.startIndex)..<close])
            // 真實 YRC 行首是 [startMs,durationMs]；舊寫法假設 [t:ms]，
            // 導致每一行都被 guard 濾掉、YRC 永遠解析出 0 行。
            let startPart = tag.hasPrefix("t:")
                ? String(tag.dropFirst(2))
                : String(tag.split(separator: ",").first ?? "")
            guard let timeMs = Int64(startPart.trimmingCharacters(in: .whitespaces)) else { continue }
            let body = String(line[line.index(after: close)...])
            let text = stripYRCMarkup(body).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { lines.append(LyricLine(timeMs: timeMs, text: text, translation: nil)) }
        }
        return lines.sorted { $0.timeMs < $1.timeMs }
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
                    // 括號內是純數字時間參數時整段跳過；否則視為舊格式 (字,offset,duration)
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
