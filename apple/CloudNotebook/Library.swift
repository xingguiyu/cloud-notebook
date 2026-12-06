import Foundation
import Observation

/// 列表里的一篇笔记
struct Note: Identifiable, Hashable {
    /// 相对笔记库根目录的路径，如 `工作/周会.md`
    let path: String
    var title: String
    var excerpt: String
    var modified: Date
    var pinned: Bool
    /// 加密笔记：磁盘上是密文信封
    var locked: Bool
    var tags: [String]

    var id: String { path }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

/// 笔记库：就是 iCloud 容器里的一个文件夹，里面是普通的 Markdown 文件。
/// 和桌面版读写的是同一个文件夹、同一种格式。
@MainActor
@Observable
final class Library {
    static let container = "iCloud.com.qxsclass.cloudnotebook"

    private(set) var root: URL?
    private(set) var notes: [Note] = []
    private(set) var folders: [String] = []
    private(set) var loading = true
    /// 没拿到 iCloud 容器（没登录 iCloud、关了 iCloud 云盘）时退回应用自己的目录
    private(set) var usingICloud = false

    /// 找到笔记库并读出笔记列表。向系统要 iCloud 容器可能要等一会儿，不能在主线程上做。
    func open() async {
        let found = await Task.detached { () -> (URL, Bool) in
            if let url = FileManager.default.url(forUbiquityContainerIdentifier: Library.container) {
                return (url.appendingPathComponent("Documents"), true)
            }
            let local = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Cloud Notebook")
            return (local, false)
        }.value
        root = found.0
        usingICloud = found.1
        try? FileManager.default.createDirectory(at: found.0, withIntermediateDirectories: true)
        await rescan()
    }

    func rescan() async {
        guard let root else { return }
        let scanned = await Task.detached { Library.scan(root) }.value
        notes = scanned.notes
        folders = scanned.folders
        loading = false
    }

    // MARK: 读写

    func read(_ path: String) -> String {
        guard let root else { return "" }
        return (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    /// 保存正文，并马上更新列表里这一篇的标题和摘要
    func save(_ path: String, markdown: String) {
        guard let root else { return }
        let url = root.appendingPathComponent(path)
        // 内容没变就不写：每写一次 iCloud 都要上传一次
        if let old = try? String(contentsOf: url, encoding: .utf8), old == markdown { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return
        }
        if let i = notes.firstIndex(where: { $0.path == path }) {
            notes[i].title = Library.title(of: markdown, path: path)
            notes[i].excerpt = Library.excerpt(of: markdown)
            notes[i].tags = Library.tags(of: markdown)
            notes[i].modified = .now
        }
    }

    /// 新建一篇空笔记，返回它的路径
    func create(in folder: String) -> String? {
        guard let root else { return nil }
        let dir = folder.isEmpty ? root : root.appendingPathComponent(folder)
        var name = "未命名.md"
        var n = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "未命名 \(n).md"
            n += 1
        }
        let path = folder.isEmpty ? name : "\(folder)/\(name)"
        let body = "# \n"
        do {
            try body.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        notes.insert(Note(path: path, title: "", excerpt: "", modified: .now, pinned: false, locked: false, tags: []), at: notes.firstIndex(where: { !$0.pinned }) ?? notes.count)
        return path
    }

    // MARK: 扫描（在后台线程上跑）

    private struct Scan {
        var notes: [Note]
        var folders: [String]
    }

    nonisolated private static func scan(_ root: URL) -> Scan {
        let fm = FileManager.default
        let pinned = Set(pinnedPaths(root))
        var notes: [Note] = []
        var folders: Set<String> = []

        func walk(_ dir: URL, _ rel: String) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: []) else { return }
            for item in items {
                let name = item.lastPathComponent
                // 其它设备新建的文件先以 `.名字.icloud` 占位：叫系统下载，下次扫描就能读到
                if name.hasPrefix("."), name.hasSuffix(".icloud") {
                    let real = String(name.dropFirst().dropLast(7))
                    try? fm.startDownloadingUbiquitousItem(at: dir.appendingPathComponent(real))
                    continue
                }
                if name.hasPrefix(".") { continue }
                let path = rel.isEmpty ? name : "\(rel)/\(name)"
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                if values?.isDirectory == true {
                    // assets 是笔记图片目录，不是分组
                    if name == "assets" { continue }
                    folders.insert(path)
                    walk(item, path)
                } else if item.pathExtension == "md" {
                    try? fm.startDownloadingUbiquitousItem(at: item)
                    let text = (try? String(contentsOf: item, encoding: .utf8)) ?? ""
                    let locked = text.hasPrefix("<!-- cloudnotebook:locked")
                    notes.append(Note(
                        path: path,
                        title: locked ? (name as NSString).deletingPathExtension : title(of: text, path: path),
                        excerpt: locked ? "" : excerpt(of: text),
                        modified: values?.contentModificationDate ?? .distantPast,
                        pinned: pinned.contains(path),
                        locked: locked,
                        tags: locked ? [] : tags(of: text)
                    ))
                }
            }
        }
        walk(root, "")
        // 置顶的在前，其余按修改时间从新到旧
        notes.sort { a, b in a.pinned != b.pinned ? a.pinned : a.modified > b.modified }
        return Scan(notes: notes, folders: folders.sorted())
    }

    /// 置顶记在笔记库里的 `.cloudnotebook/meta.json`，和桌面版共用
    nonisolated private static func pinnedPaths(_ root: URL) -> [String] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(".cloudnotebook/meta.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return json["pinned"] as? [String] ?? []
    }

    // MARK: 从正文里取标题、摘要、标签

    /// 去掉开头的 front matter（`---` 包起来的那段）
    nonisolated static func body(of text: String) -> String {
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---\n", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) else { return text }
        return String(text[end.upperBound...])
    }

    nonisolated static func title(of text: String, path: String) -> String {
        for line in body(of: text).split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("# ") {
                let t = decodeEntities(String(line.dropFirst(2))).trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { return t }
            }
            break
        }
        return ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    nonisolated static func excerpt(of text: String) -> String {
        var lines: [String] = []
        var inCode = false
        var skippedTitle = false
        for raw in body(of: text).split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if inCode { continue }
            if !skippedTitle, line.hasPrefix("# ") { skippedTitle = true; continue }
            if line.hasPrefix("![") || line.hasPrefix("|") { continue }
            let plain = decodeEntities(line)
                .replacingOccurrences(of: #"(^|\s)#[^\s#]+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[#>*_`\[\]]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if !plain.isEmpty { lines.append(plain) }
            if lines.joined().count > 160 { break }
        }
        return String(lines.joined(separator: " ").prefix(200))
    }

    nonisolated static func tags(of text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"(?:^|\s)#([^\s#]+)"#, options: [.anchorsMatchLines]) else { return [] }
        let body = body(of: text)
        var seen: [String] = []
        for m in re.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            if let r = Range(m.range(at: 1), in: body) {
                let tag = String(body[r])
                if !seen.contains(tag) { seen.append(tag) }
            }
        }
        return seen
    }

    nonisolated private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&#x20;", with: " ").replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
    }
}
