import Foundation

/// LyricLine 的文字欄位名稱未在本次檢視範圍內確認，
/// 以 Mirror 取最長的字串子欄位作為歌詞文字，避免猜欄位名造成編譯失敗。
/// 之後確認欄位名可直接改為 line.text 之類的存取。
enum LyricTextExtractor {
    static func text(of line: LyricLine) -> String {
        var best = ""
        for child in Mirror(reflecting: line).children {
            if let value = child.value as? String, value.count > best.count {
                best = value
            }
        }
        return best
    }

    static func currentAndNext(lyrics: [LyricLine], activeIndex: Int?) -> (current: String, next: String) {
        guard let index = activeIndex, lyrics.indices.contains(index) else {
            return ("", lyrics.first.map { text(of: $0) } ?? "")
        }
        let next = lyrics.indices.contains(index + 1) ? text(of: lyrics[index + 1]) : ""
        return (text(of: lyrics[index]), next)
    }
}
