import Foundation

/// 从 Markdown 正文里取标题、摘要、标签，规则和桌面版 `src/vault.ts` 一致
enum NoteText {
    static let lockedMark = "<!-- cloudnotebook:locked "

    /// 去掉开头的 front matter（`---` 包起来的那段）
    static func body(of text: String) -> String {
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---\n", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) else { return text }
        return String(text[end.upperBound...])
    }

    /// 头部里的键和值
    static func front(of text: String) -> [String: String] {
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---\n") else { return [:] }
        var out: [String: String] = [:]
        for line in text[..<end.lowerBound].split(separator: "\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            out[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        }
        return out
    }

    /// 头部里的文档状态
    static func status(of text: String) -> DocStatus? { front(of: text)["status"].flatMap(DocStatus.init) }

    static func title(of text: String) -> String? {
        for line in body(of: text).split(separator: "\n") where line.hasPrefix("# ") {
            let t = plain(String(line.dropFirst(2)))
            return t.isEmpty ? nil : t
        }
        return nil
    }

    static func excerpt(of text: String) -> String {
        var out = ""
        var inCode = false
        var skippedTitle = false
        for raw in body(of: text).split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if inCode || line.hasPrefix("![") || line.hasPrefix("|") || line.hasPrefix("<!--") { continue }
            if !skippedTitle, line.hasPrefix("# ") { skippedTitle = true; continue }
            let t = plain(line.replacing(/(^|\s)#[^\s#]+/, with: "").replacing(/^([-*+]|\d+\.)\s+(\[[ xX]\]\s*)?/, with: "").replacing(/^[#>]+\s*/, with: ""))
            if !t.isEmpty { out += (out.isEmpty ? "" : " ") + t }
            if out.count > 160 { break }
        }
        return String(out.prefix(200))
    }

    static func words(of text: String) -> Int { body(of: text).unicodeScalars.reduce(0) { $0 + ($1.properties.isWhitespace ? 0 : 1) } }

    static func images(of text: String) -> [String] {
        guard text.contains("](") else { return [] }
        return text.matches(of: /!\[[^\]]*\]\((assets\/[^)\s]+)\)/).prefix(3).map { String($0.1).removingPercentEncoding ?? String($0.1) }.filter { !$0.contains("..") }
    }

    static func hasTodo(_ text: String) -> Bool {
        text.contains("[ ]") && text.split(separator: "\n").contains { $0.firstMatch(of: /^\s*[-*+]\s+\[ \]/) != nil }
    }

    static func tags(of text: String) -> [String] {
        var seen: [String] = []
        var inCode = false
        for line in body(of: text).split(separator: "\n") {
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if inCode || line.hasPrefix("    ") { continue }
            for m in line.matches(of: /(?:^|\s)#([^\s#`]+)/) where !seen.contains(String(m.1)) { seen.append(String(m.1)) }
        }
        return seen
    }

    /// 去掉行内记号
    private static func plain(_ s: String) -> String {
        var t = s
            .replacing(/!?\[([^\]]*)\]\([^)]*\)/) { $0.output.1 }
            .replacing(/(\*\*|__|~~|==|`)/, with: "")
            .replacing(/\\([\\`*_{}\[\]()#+\-.!~|<>])/) { $0.output.1 }
        for (a, b) in [("&#x20;", " "), ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] { t = t.replacingOccurrences(of: a, with: b) }
        return t.trimmingCharacters(in: .whitespaces)
    }
}
