import Foundation

/// TTML 逐字歌詞解析（對齊 upstream parseTtmlLyrics 的語意：
/// KaraokeLine 的 syllables -> words、translation 另外保留）。
///
/// upstream 用 accompanist-lyrics 的 AutoParser；iOS 無對應函式庫，
/// 這裡以 XMLParser 處理 Apple Music / AMLL 常見的 TTML 形態：
///   <p begin="0:12.345" end="0:15.000">
///     <span begin="0:12.345" end="0:12.600">字</span>...
///     <span ttm:role="x-translation">翻譯</span>
///   </p>
/// 沒有逐字 span 的 <p> 退回整行（words 為空，UI 整行高亮）。
enum TTMLLyricParser {

    /// 對齊 upstream isTtmlLyrics：`<tt` 標籤。
    static func isTTML(_ content: String) -> Bool {
        content.range(of: #"<\s*tt(\s|>)"#,
                      options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func parse(_ content: String) -> [LyricLine] {
        guard let data = content.data(using: .utf8) else { return [] }
        let delegate = TTMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        _ = parser.parse()
        // 解析中途出錯時仍回傳已收集的行，不要整首空白
        return delegate.lines
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.timeMs < $1.timeMs }
    }

    /// TTML 時間：`hh:mm:ss.mmm` / `mm:ss.mmm` / `ss.mmm` / `12.345s` / `12345ms` / `2m`。
    static func parseTimeMs(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        if value.contains(":") {
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 || parts.count == 3 else { return nil }
            var totalSeconds = 0.0
            for (index, part) in parts.enumerated() {
                guard let number = Double(part) else { return nil }
                let multiplier = pow(60.0, Double(parts.count - 1 - index))
                totalSeconds += number * multiplier
            }
            return Int64((totalSeconds * 1000).rounded())
        }
        let lower = value.lowercased()
        if lower.hasSuffix("ms"), let number = Double(lower.dropLast(2)) {
            return Int64(number.rounded())
        }
        if lower.hasSuffix("s"), let number = Double(lower.dropLast()) {
            return Int64((number * 1000).rounded())
        }
        if lower.hasSuffix("m"), let number = Double(lower.dropLast()) {
            return Int64((number * 60_000).rounded())
        }
        if lower.hasSuffix("h"), let number = Double(lower.dropLast()) {
            return Int64((number * 3_600_000).rounded())
        }
        // 裸數字視為秒（部分產生器省略單位）
        if let number = Double(lower) {
            return Int64((number * 1000).rounded())
        }
        return nil
    }
}

// MARK: - XMLParser delegate

private final class TTMLDelegate: NSObject, XMLParserDelegate {

    private(set) var lines: [LyricLine] = []

    /// 目前 <p> 的累積狀態
    private var lineBeginMs: Int64?
    private var lineEndMs: Int64?
    private var lineWords: [LyricWord] = []
    private var linePlainText = ""
    private var lineTranslation: String?
    private var inParagraph = false

    /// 目前 <span> 堆疊（span 可巢狀：外層逐字、內層注音/翻譯）
    private struct SpanContext {
        var beginMs: Int64?
        var endMs: Int64?
        var role: String?
        var text = ""
        /// 已由內層 span 產出逐字時，外層不再重複產出
        var producedWord = false
    }
    private var spanStack: [SpanContext] = []

    private func localName(_ elementName: String) -> String {
        // shouldProcessNamespaces=false 時名稱可能帶字首（tt:p），取冒號後段
        elementName.split(separator: ":").last.map(String.init) ?? elementName
    }

    private func attribute(_ name: String, in attributes: [String: String]) -> String? {
        if let value = attributes[name] { return value }
        // ttm:role / xml:lang 等帶字首屬性
        for (key, value) in attributes where key.hasSuffix(":" + name) {
            return value
        }
        return nil
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        switch localName(elementName) {
        case "p":
            inParagraph = true
            lineBeginMs = TTMLLyricParser.parseTimeMs(attribute("begin", in: attributeDict))
            lineEndMs = TTMLLyricParser.parseTimeMs(attribute("end", in: attributeDict))
            if lineEndMs == nil,
               let begin = lineBeginMs,
               let dur = TTMLLyricParser.parseTimeMs(attribute("dur", in: attributeDict)) {
                lineEndMs = begin + dur
            }
            lineWords = []
            linePlainText = ""
            lineTranslation = nil
            spanStack = []
        case "span" where inParagraph:
            var context = SpanContext()
            context.beginMs = TTMLLyricParser.parseTimeMs(attribute("begin", in: attributeDict))
            context.endMs = TTMLLyricParser.parseTimeMs(attribute("end", in: attributeDict))
            if context.endMs == nil,
               let begin = context.beginMs,
               let dur = TTMLLyricParser.parseTimeMs(attribute("dur", in: attributeDict)) {
                context.endMs = begin + dur
            }
            context.role = attribute("role", in: attributeDict)?.lowercased()
            spanStack.append(context)
        case "br" where inParagraph:
            appendText(" ")
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inParagraph else { return }
        appendText(string)
    }

    private func appendText(_ string: String) {
        // TTML 版面換行/縮排不是歌詞內容（對齊 upstream withoutTtmlLayoutWhitespace）
        let cleaned = string
            .replacingOccurrences(of: "\r\n", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        guard !cleaned.isEmpty else { return }
        if spanStack.isEmpty {
            if let last = lineWords.last {
                // span 之間的文字（英文單字間空格、標點）不能丟：
                // 空格併到前一字尾，其餘文字以零長度逐欄位保留。
                if cleaned.trimmingCharacters(in: .whitespaces).isEmpty {
                    lineWords[lineWords.count - 1] = LyricWord(
                        text: last.text + " ", startMs: last.startMs, endMs: last.endMs)
                } else {
                    lineWords.append(LyricWord(text: cleaned,
                                               startMs: last.endMs, endMs: last.endMs))
                }
            } else {
                linePlainText += cleaned
            }
        } else {
            spanStack[spanStack.count - 1].text += cleaned
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        switch localName(elementName) {
        case "span" where inParagraph && !spanStack.isEmpty:
            let context = spanStack.removeLast()
            let text = context.text
            let role = context.role ?? ""
            if role.contains("translation") {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { lineTranslation = trimmed }
            } else if role.contains("roman") || role.contains("x-bg") {
                // 注音 / 背景和聲不併入主行，避免逐字時間軸錯位
            } else if let begin = context.beginMs, !text.isEmpty {
                if !context.producedWord {
                    lineWords.append(LyricWord(
                        text: text,
                        startMs: begin,
                        endMs: max(begin, context.endMs ?? lineEndMs ?? begin)
                    ))
                }
                markParentProduced()
            } else if !text.isEmpty {
                // 無時間的 span：文字併回上層或整行
                if spanStack.isEmpty {
                    linePlainText += text
                } else {
                    spanStack[spanStack.count - 1].text += text
                }
            }
        case "p" where inParagraph:
            finishLine()
            inParagraph = false
        default:
            break
        }
    }

    private func markParentProduced() {
        guard !spanStack.isEmpty else { return }
        spanStack[spanStack.count - 1].producedWord = true
        // 內層逐字的文字同時是外層文字的一部分，但外層不產字；
        // 整行文字以 words 串接為準，不需再累積。
    }

    private func finishLine() {
        let words = lineWords.sorted { $0.startMs < $1.startMs }
        let wordText = words.map(\.text).joined()
        let text = (wordText.isEmpty ? linePlainText : wordText)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let startMs = lineBeginMs ?? words.first?.startMs ?? 0
        lines.append(LyricLine(
            timeMs: startMs,
            text: text,
            translation: lineTranslation,
            words: words,
            endTimeMs: lineEndMs ?? words.last?.endMs
        ))
    }
}
