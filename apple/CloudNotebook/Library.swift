import Foundation
import Observation

/// 列表里的一篇笔记
struct Note: Identifiable, Hashable {
    /// 相对笔记库根目录的路径，如 `工作/周会.md`
    let path: String
    var title: String
    var excerpt: String
    var tags: [String]
    var modified: Date
    var created: Date
    var pinned: Bool
    /// 加密笔记：磁盘上是密文
    var locked: Bool
    /// 正文还没读到（多半还在 iCloud 上没下载完）
    var missing: Bool
    /// 两台设备同时改过，系统留下了不止一个版本，等用户选
    var conflicted = false
    /// 项目文档的状态；普通笔记没有
    var status: DocStatus?
    /// 正文字数（不算空白）
    var words = 0
    /// 开头几张图，相对这篇笔记的位置
    var images: [String] = []
    /// 还有没勾掉的待办
    var todo = false
    /// 任务单的信息；别的笔记没有
    var task: TaskInfo?

    var id: String { path }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

struct TrashItem: Decodable, Identifiable {
    let id: String
    let path: String
    let deleted_at: Double
    let is_dir: Bool
    var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
    var deleted: Date { Date(timeIntervalSince1970: deleted_at / 1000) }
}

/// 列表的排序方式，和桌面版同样的几种
enum Sort: String, CaseIterable, Identifiable {
    case modified, oldest, created, title, manual
    var id: String { rawValue }
    var label: String {
        switch self {
        case .modified: String(localized: "最近修改")
        case .oldest: String(localized: "最早修改")
        case .created: String(localized: "创建日期")
        case .title: String(localized: "标题")
        case .manual: String(localized: "手动（长按拖动）")
        }
    }
}

/// 列表里看哪些笔记
enum Scope: Hashable {
    case all, untagged, todo, today, pinned, locked, tasks, folder(String), tag(String), trash, safe

    var title: String {
        switch self {
        case .all: String(localized: "全部笔记")
        case .folder(let f): (f as NSString).lastPathComponent
        case .tag(let t): "#" + t
        case .untagged: String(localized: "未打标签")
        case .todo: String(localized: "待办")
        case .today: String(localized: "今天")
        case .pinned: String(localized: "已置顶")
        case .locked: String(localized: "已加密")
        case .tasks: String(localized: "AI 任务")
        case .trash: String(localized: "回收站")
        case .safe: String(localized: "证件夹")
        }
    }

    /// 按内容自动归的几类
    static let smart: [Scope] = [.untagged, .todo, .today, .pinned, .locked]
    var icon: String {
        switch self {
        case .all: "tray.full"
        case .untagged: "tag.slash"
        case .todo: "checkmark.square"
        case .today: "calendar"
        case .pinned: "pin"
        case .locked: "lock"
        case .tasks: "checklist"
        case .folder: "folder"
        case .tag: "number"
        case .trash: "trash"
        case .safe: "lock.shield"
        }
    }
}

/// 笔记库：一个普通文件夹，里面是 Markdown 文件，和桌面版是同一个、同一种格式。
/// 读写都经过共用的 Rust 核心（`Core`），这里管的是界面要用的状态。
@MainActor
@Observable
final class Library {
    static let container = "iCloud.com.qxsclass.cloudnotebook"
    private static let metaFile = ".cloudnotebook/meta.json"

    private struct Entry: Decodable {
        let path: String
        let is_dir: Bool
        let modified: Double
        let created: Double
        let children: [Entry]
    }
    private struct Snapshot: Decodable {
        struct Cached: Decodable { let path: String; let modified: Double; let content: String }
        let tree: [Entry]
        let notes: [Cached]
    }
    private struct Hit: Decodable { let path: String }
    private struct LockStatus: Decodable { let configured: Bool; let unlocked: Bool; let hint: String? }

    private(set) var root: URL?
    private(set) var usingICloud = false
    private(set) var loading = true
    private(set) var notes: [Note] = []
    private(set) var folders: [String] = []
    /// 要告诉用户的错误
    var problem: String?

    /// 磁盘上的原文（加密笔记就是密文）
    private var contents: [String: String] = [:]
    private var diskModified: [String: Double] = [:]
    /// 置顶的笔记，按置顶区里的先后
    private var pinned: [String] = []
    /// 手动排序的先后。存在笔记库里，和桌面版共用
    private var order: [String] = []
    /// 排序方式各台设备各记各的
    var sort = Sort(rawValue: UserDefaults.standard.string(forKey: "sort") ?? "") ?? .modified {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "sort"); arrange() }
    }
    /// 列表里现在这份摘要是按哪份内容算的
    private var described: [String: String] = [:]
    /// 有冲突的笔记
    private var conflicts: Set<String> = []
    /// 有保存还没写完的笔记：重新扫描时以内存里的为准
    private var saving: [String: Int] = [:]
    private var scanning = false
    private var scanAgain = false
    /// 重新扫描过一遍之后调用：证件夹的数据也在笔记库里，跟着刷新
    @ObservationIgnored var changed: (() -> Void)?
    @ObservationIgnored private var query: NSMetadataQuery?
    @ObservationIgnored private var rescanTask: Task<Void, Never>?

    var tags: [String] { Array(Set(notes.flatMap(\.tags))).sorted() }

    // MARK: 打开

    func open() async {
        guard root == nil else { return }
        let found = await Task.detached { Library.locate() }.value
        let data = Self.dataFolder(test: found.test)
        do {
            try await Core.run("open", ["root": found.url.path, "data": data.path])
        } catch {
            problem = error.localizedDescription
            loading = false
            return
        }
        root = found.url
        usingICloud = found.icloud
        // 先用上次的缓存画出列表，再在后台对照磁盘
        if let snap: Snapshot = try? await Core.optional("snapshot") {
            for n in snap.notes { contents[n.path] = n.content; diskModified[n.path] = n.modified }
            rebuild(snap.tree)
        }
        await loadPins()
        await refreshLock()
        await rescan()
        if found.icloud { watchICloud() }
    }

    /// 应用自己的数据：索引库、项目绑定。Mac 上「应用支持」是所有应用共用的，要再分一层
    nonisolated static func dataFolder(test: Bool) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(test ? "CloudNotebook-test" : Bundle.main.bundleIdentifier ?? "CloudNotebook")
    }

    nonisolated private static func locate() -> (url: URL, icloud: Bool, test: Bool) {
        let fm = FileManager.default
        #if DEBUG
        // 开发时指到一个测试文件夹，不碰真的笔记库
        if let dir = ProcessInfo.processInfo.environment["CN_ROOT"] { return (SelfTest.root(dir), false, true) }
        #endif
        if let url = fm.url(forUbiquityContainerIdentifier: container) {
            return (url.appendingPathComponent("Documents"), true, false)
        }
        return (fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Cloud Notebook"), false, false)
    }

    /// 别的设备改了笔记，系统会更新这个查询的结果：攒一小会儿再重新扫描
    private func watchICloud() {
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        q.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)
        for name in [Notification.Name.NSMetadataQueryDidUpdate, .NSMetadataQueryDidFinishGathering] {
            NotificationCenter.default.addObserver(forName: name, object: q, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rescanSoon() }
            }
        }
        q.start()
        query = q
    }

    private func rescanSoon() {
        rescanTask?.cancel()
        rescanTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { await rescan() }
        }
    }

    // MARK: 扫描

    func rescan() async {
        guard root != nil else { return }
        // 正在扫描时又来一次：这一轮结束后再扫一遍，不并排跑
        if scanning { scanAgain = true; return }
        scanning = true
        defer { scanning = false; loading = false }
        repeat {
            scanAgain = false
            if usingICloud { try? await Core.run("download") }
            guard let tree: [Entry] = try? await Core.call("tree") else { return }
            let files = Self.flatten(tree)
            let live = Set(files.map(\.path))
            for p in contents.keys where !live.contains(p) && saving[p] == nil { contents[p] = nil; diskModified[p] = nil }
            let stale = files.filter { contents[$0.path] == nil || diskModified[$0.path] != $0.modified }
            if !stale.isEmpty, let texts: [String: String] = try? await Core.call("read_many", ["paths": stale.map(\.path)]) {
                for f in stale where saving[f.path] == nil {
                    guard let text = texts[f.path] else { continue }
                    // 内容真的变了（别的设备改的）才丢掉解开的明文；自己刚存的不算，否则存一次就锁上一次
                    if contents[f.path] != text { plain[f.path] = nil }
                    contents[f.path] = text
                    diskModified[f.path] = f.modified
                }
            }
            await findConflicts(files.map(\.path))
            await loadPins()
            rebuild(tree)
            changed?()
        } while scanAgain
    }

    private static func flatten(_ es: [Entry]) -> [Entry] { es.flatMap { $0.is_dir ? flatten($0.children) : [$0] } }
    private static func dirs(_ es: [Entry]) -> [String] { es.filter(\.is_dir).flatMap { [$0.path] + dirs($0.children) } }

    private func rebuild(_ tree: [Entry]) {
        folders = Self.dirs(tree)
        let old = Dictionary(uniqueKeysWithValues: notes.map { ($0.path, $0) })
        let pins = Set(pinned)
        var next = Self.flatten(tree).map { f -> Note in
            var modified = Date(timeIntervalSince1970: f.modified / 1000)
            // 正在保存的：内存里的修改时间更新
            if saving[f.path] != nil, let o = old[f.path] { modified = o.modified }
            let created = f.created > 0 ? Date(timeIntervalSince1970: f.created / 1000) : modified
            // 内容没变的不重新算：笔记多的时候，每次扫描都算一遍摘要和字数会卡
            if var same = old[f.path], let seen = described[f.path], seen == contents[f.path] {
                (same.modified, same.created, same.pinned, same.conflicted) = (modified, created, pins.contains(f.path), false)
                return same
            }
            described[f.path] = contents[f.path]
            return Self.describe(f.path, contents[f.path], modified: modified, created: created, pinned: pins.contains(f.path))
        }
        // 刚新建、还没落盘的笔记先留着
        let have = Set(next.map(\.path))
        next += notes.filter { saving[$0.path] != nil && !have.contains($0.path) }
        for i in next.indices where conflicts.contains(next[i].path) { next[i].conflicted = true }
        notes = next
        arrange()
    }

    private func arrange() {
        let pin = Dictionary(pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let hand = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let sort = sort
        notes.sort { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if a.pinned { return (pin[a.path] ?? .max) < (pin[b.path] ?? .max) }
            switch sort {
            case .modified: return a.modified > b.modified
            case .oldest: return a.modified < b.modified
            case .created: return a.created > b.created
            case .title: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case .manual:
                // 没排过的（新笔记）放最前，按修改时间
                let (x, y) = (hand[a.path] ?? -1, hand[b.path] ?? -1)
                return x == y ? a.modified > b.modified : x < y
            }
        }
    }

    /// 在列表里拖动了一篇。`list` 是当前显示的这些；置顶的和普通的各排各的，拖过界就停在自己那一区的边上
    func reorder(_ list: [Note], from: IndexSet, to: Int) {
        var next = list
        next.move(fromOffsets: from, toOffset: to)
        if from.contains(where: { list[$0].pinned }) {
            let mine = next.filter(\.pinned).map(\.path)
            pinned = mine + pinned.filter { !mine.contains($0) }
            arrange()
        } else {
            let mine = next.filter { !$0.pinned }.map(\.path)
            // 没显示在当前分类里的笔记，相对先后不变
            order = mine + order.filter { !mine.contains($0) }
            if sort != .manual { sort = .manual } else { arrange() }
        }
        Task { await savePins() }
    }

    private static func describe(_ path: String, _ text: String?, modified: Date, created: Date, pinned: Bool) -> Note {
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let locked = text?.contains(NoteText.lockedMark) ?? false
        return Note(
            path: path,
            title: text.flatMap(NoteText.title) ?? file,
            excerpt: locked ? "" : text.map(NoteText.excerpt) ?? "",
            tags: locked ? [] : text.map(NoteText.tags) ?? [],
            modified: modified, created: created, pinned: pinned, locked: locked, missing: text == nil,
            status: locked ? nil : text.flatMap(NoteText.status),
            words: locked ? 0 : text.map(NoteText.words) ?? 0,
            images: locked ? [] : text.map(NoteText.images) ?? [],
            todo: locked ? false : text.map(NoteText.hasTodo) ?? false,
            task: locked ? nil : text.flatMap(TaskInfo.init)
        )
    }

    // MARK: 查找

    func note(_ path: String?) -> Note? { notes.first { $0.path == path } }

    /// 所有任务单，最近动过的在前
    var tasks: [Note] { notes.filter { $0.task != nil }.sorted { $0.modified > $1.modified } }

    func list(_ scope: Scope) -> [Note] {
        switch scope {
        case .all, .trash, .safe: notes
        case .untagged: notes.filter { $0.tags.isEmpty && !$0.locked && !$0.missing }
        case .todo: notes.filter(\.todo)
        case .today: notes.filter { Calendar.current.isDateInToday($0.modified) }
        case .pinned: notes.filter(\.pinned)
        case .locked: notes.filter(\.locked)
        case .tasks: tasks
        case .folder(let f): notes.filter { $0.folder == f || $0.folder.hasPrefix(f + "/") }
        case .tag(let t): notes.filter { $0.tags.contains { $0 == t || $0.hasPrefix(t + "/") } }
        }
    }

    /// 正文里出现这些词的笔记（走核心的全文索引）
    func find(_ text: String) async -> Set<String> {
        let hits: [Hit]? = try? await Core.call("find", ["query": text])
        return Set((hits ?? []).map(\.path))
    }

    // MARK: 读写

    /// 编辑器要显示的内容；加密笔记没解锁、或者还没下载到时是 nil
    func text(_ path: String) -> String? {
        guard let raw = contents[path] else { return nil }
        return raw.contains(NoteText.lockedMark) ? plain[path] : raw
    }

    func save(_ path: String, markdown: String) {
        guard let old = contents[path], text(path) != markdown else { return }
        if old.contains(NoteText.lockedMark) {
            // 上锁前都先让编辑器交过稿，锁上之后再来的不收：收了明文又会留在内存里，也没有密钥可存
            guard unlocked, plain[path] != nil else { return }
            plain[path] = markdown
            write(path) { try await Core.call("seal", ["markdown": markdown]) }
        } else {
            contents[path] = markdown
            write(path) { markdown }
        }
    }

    /// 还有没写完的保存
    var writing: Bool { !saving.isEmpty }

    /// 等这一篇存完。移动、删除前都要等：否则后台那次保存会按旧路径再写出一个文件
    private func settled(_ path: String) async {
        while saving[path] != nil { try? await Task.sleep(for: .milliseconds(30)) }
    }

    /// 列表立刻更新，文件在后台写
    private func write(_ path: String, _ make: @escaping () async throws -> String) {
        let pin = pinned.contains(path)
        func show(_ text: String) {
            let i = notes.firstIndex { $0.path == path }
            var n = Self.describe(path, text, modified: .now, created: i.map { notes[$0].created } ?? .now, pinned: pin)
            n.conflicted = conflicts.contains(path)
            described[path] = text
            if let i { notes[i] = n } else { notes.append(n) }
            arrange()
        }
        if let now = contents[path] { show(now) }
        saving[path, default: 0] += 1
        Task {
            do {
                let text = try await make()
                contents[path] = text
                show(text)
                try await Core.run("write", ["path": path, "content": text])
            } catch {
                problem = String(localized: "没能保存「\(note(path)?.title ?? path)」：\(error.localizedDescription)")
            }
            saving[path, default: 1] -= 1
            if saving[path] == 0 { saving[path] = nil }
        }
    }

    /// 新建一篇，马上返回路径，文件在后台写
    func create(in scope: Scope) -> String {
        var dir = ""
        var body = "# \n"
        if case .folder(let f) = scope { dir = f + "/" }
        if case .tag(let t) = scope { body += "\n#\(t)\n" }
        let untitled = String(localized: "未命名")
        var path = "\(dir)\(untitled).md"
        var n = 2
        while contents[path] != nil || notes.contains(where: { $0.path == path }) { path = "\(dir)\(untitled) \(n).md"; n += 1 }
        contents[path] = body
        write(path) { body }
        return path
    }

    /// 离开一篇还叫「未命名」的笔记时，按标题给文件改个像样的名字。返回新路径
    @discardableResult
    func tidyName(_ path: String) async -> String {
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard file.hasPrefix("未命名") || file.hasPrefix("Untitled"), saving[path] == nil,
              let text = contents[path], let title = NoteText.title(of: text) else { return path }
        let name = String(title.replacing(/[\/\\:*?"<>|\n]/, with: " ").trimmingCharacters(in: CharacterSet(charactersIn: ". ")).prefix(60))
        guard !name.isEmpty, name != file else { return path }
        return await move(path, to: (path as NSString).deletingLastPathComponent, name: name)
    }

    @discardableResult
    func move(_ path: String, to folder: String, name: String? = nil) async -> String {
        await settled(path)
        let base = name ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let dir = folder.isEmpty ? "" : folder + "/"
        var to = "\(dir)\(base).md"
        if to == path { return path }
        var n = 2
        while contents[to] != nil { to = "\(dir)\(base) \(n).md"; n += 1 }
        do {
            try await Core.run("rename", ["from": path, "to": to])
        } catch {
            problem = error.localizedDescription
            return path
        }
        contents[to] = contents.removeValue(forKey: path)
        plain[to] = plain.removeValue(forKey: path)
        diskModified[path] = nil
        if pinned.contains(path) || order.contains(path) {
            pinned = pinned.map { $0 == path ? to : $0 }
            order = order.map { $0 == path ? to : $0 }
            await savePins()
        }
        await rescan()
        return to
    }

    // MARK: 置顶。记在笔记库的 meta.json 里，和桌面版共用，跟着同步

    func togglePin(_ path: String) {
        if let i = pinned.firstIndex(of: path) { pinned.remove(at: i) } else { pinned.append(path) }
        if let i = notes.firstIndex(where: { $0.path == path }) { notes[i].pinned.toggle() }
        arrange()
        Task { await savePins() }
    }

    private func readMeta() async -> [String: Any]? {
        guard let text: String = try? await Core.call("read", ["path": Self.metaFile]) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    private func loadPins() async {
        // 自己的改动还没写完时不读，免得刚拖好的顺序又跳回去
        guard savingMeta == 0, let meta = await readMeta(), savingMeta == 0 else { return }
        pinned = meta["pinned"] as? [String] ?? []
        order = meta["order"] as? [String] ?? []
    }

    private var savingMeta = 0
    private func savePins() async {
        savingMeta += 1
        defer { savingMeta -= 1 }
        var meta = await readMeta()
        // 文件在但读不出来（没下载完、写坏了）：不能拿空的去覆盖，桌面版的排序等信息也在里面
        if meta == nil, let root, FileManager.default.fileExists(atPath: root.appendingPathComponent(Self.metaFile).path) {
            problem = String(localized: "置顶没能保存：设置文件暂时读不到")
            return
        }
        meta = meta ?? [:]
        meta?["pinned"] = pinned
        meta?["order"] = order
        guard let data = try? JSONSerialization.data(withJSONObject: meta ?? [:], options: [.prettyPrinted, .sortedKeys]) else { return }
        do {
            try await Core.run("write", ["path": Self.metaFile, "content": String(decoding: data, as: UTF8.self)])
        } catch { problem = error.localizedDescription }
    }

    // MARK: 回收站

    func trash(_ path: String) async {
        await settled(path)
        do {
            try await Core.run("trash", ["path": path])
            contents[path] = nil
            plain[path] = nil
            notes.removeAll { $0.path == path }
            if pinned.contains(path) { pinned.removeAll { $0 == path }; await savePins() }
        } catch { problem = error.localizedDescription }
    }

    func trashed() async -> [TrashItem] { (try? await Core.call("trash_list")) ?? [] }

    func restore(_ item: TrashItem) async {
        do {
            let _: String = try await Core.call("restore", ["id": item.id, "path": item.path])
            await rescan()
        } catch { problem = error.localizedDescription }
    }

    func deleteForever(_ item: TrashItem) async {
        do { try await Core.run("delete_forever", ["id": item.id]) } catch { problem = error.localizedDescription }
    }

    // MARK: 历史版本。存在笔记库的 .history 里，和桌面版共用；加密笔记不留历史

    struct Version: Decodable, Identifiable, Hashable {
        let id: String
        let size: Int
        var date: Date { Date(timeIntervalSince1970: (Double(id) ?? 0) / 1000) }
    }

    func history(_ path: String) async -> [Version] { (try? await Core.call("history_list", ["path": path])) ?? [] }
    func historyText(_ path: String, _ id: String) async -> String? { try? await Core.call("history_read", ["path": path, "id": id]) }

    /// 恢复到某个版本。现在的内容会先存成一个历史版本，所以恢复错了还能再恢复回来
    func restoreVersion(_ path: String, _ id: String) async {
        do {
            await settled(path)
            let text: String = try await Core.call("history_restore", ["path": path, "id": id])
            contents[path] = text
            await rescan()
        } catch { problem = error.localizedDescription }
    }

    // MARK: 两台设备同时改了同一篇

    /// iCloud 遇到这种情况会自己挑一份当现在的版本，另一份留着等应用处理。不处理就永远没人知道它存在
    struct Rival: Identifiable {
        let id: Int
        let device: String
        let date: Date
        let text: String
    }

    private func findConflicts(_ paths: [String]) async {
        guard let root, usingICloud else {
            #if DEBUG
            conflicts = Set(fakeRivals.keys)
            #endif
            return
        }
        let found = await Task.detached { () -> Set<String> in
            // 证件夹的条目不用人来选：每条都带修改时间，把另一份放到旁边，核心读列表时会留较新的那份
            let safe = root.appendingPathComponent(".cloudnotebook/safe/items")
            for f in (try? FileManager.default.contentsOfDirectory(at: safe, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
                let rivals = NSFileVersion.unresolvedConflictVersionsOfItem(at: f) ?? []
                for (i, v) in rivals.enumerated() {
                    let beside = f.deletingPathExtension().appendingPathExtension("rival\(i).json")
                    if (try? FileManager.default.copyItem(at: v.url, to: beside)) != nil { v.isResolved = true }
                }
                if !rivals.isEmpty, rivals.allSatisfy(\.isResolved) { try? NSFileVersion.removeOtherVersionsOfItem(at: f) }
            }
            return Set(paths.filter { NSFileVersion.unresolvedConflictVersionsOfItem(at: root.appendingPathComponent($0))?.isEmpty == false })
        }.value
        conflicts = found
        // 任务单只追加不改写，两份直接并到一起，不用人来选
        for path in found where contents[path].flatMap(TaskInfo.init) != nil { await mergeTask(path, root) }
        #if DEBUG
        conflicts.formUnion(fakeRivals.keys)
        #endif
    }

    private func mergeTask(_ path: String, _ root: URL) async {
        let url = root.appendingPathComponent(path)
        // 先记下这一轮看到的是哪几份，只处理它们：合并期间又同步来的，留到下一轮
        let others = await Task.detached { NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] }.value
        for v in others {
            guard let text = try? String(contentsOf: v.url, encoding: .utf8),
                  let done: Bool = try? await Core.call("task_merge", ["path": path, "other": text]), done else { return }
            v.isResolved = true
            try? v.remove()
        }
        conflicts.remove(path)
    }

    #if DEBUG
    /// 自测用：真的冲突只有两台设备连着 iCloud 才会出现，造不出来
    var fakeRivals: [String: [Rival]] = [:]
    #endif

    /// 另外的那几份。加密笔记要先解锁才看得到内容
    func rivals(_ path: String) async -> [Rival] {
        #if DEBUG
        if let f = fakeRivals[path] { return f }
        #endif
        guard let root else { return [] }
        let url = root.appendingPathComponent(path)
        let raw = await Task.detached {
            (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).enumerated().map { i, v in
                Rival(id: i, device: v.localizedNameOfSavingComputer ?? "", date: v.modificationDate ?? .distantPast, text: (try? String(contentsOf: v.url, encoding: .utf8)) ?? "")
            }
        }.value
        var out: [Rival] = []
        for r in raw {
            guard r.text.contains(NoteText.lockedMark) else { out.append(r); continue }
            if let plain: String = try? await Core.call("unseal", ["envelope": r.text]) { out.append(Rival(id: r.id, device: r.device, date: r.date, text: plain)) }
        }
        return out
    }

    /// 改文档状态；nil 是不再当项目文档
    func mark(_ path: String, _ status: DocStatus?) async {
        guard let now = contents[path], !now.contains(NoteText.lockedMark) else { return }
        do {
            var args: [String: Any] = ["content": now]
            if let status { args["status"] = status.rawValue }
            let next: String = try await Core.call("docs_mark", args)
            // 等结果的这会儿又打了字：以新的为准，不拿旧文覆盖
            guard contents[path] == now else { return await mark(path, status) }
            if next != now { save(path, markdown: next) }
        } catch { problem = error.localizedDescription }
    }

    enum Verdict { case keepCurrent, use(Rival), keepBoth }

    /// 用户选好了。没选中的那份也不直接丢：普通笔记存进历史版本，加密笔记另存成一篇
    func settle(_ path: String, _ verdict: Verdict) async {
        guard let root, let current = text(path) else { return }
        let others = await rivals(path)
        let locked = contents[path]?.contains(NoteText.lockedMark) == true
        do {
            func beside(_ text: String) async throws {
                let base = (path as NSString).deletingPathExtension
                var to = "\(base) 2.md"
                var n = 3
                while contents[to] != nil { to = "\(base) \(n).md"; n += 1 }
                let body: String = locked ? try await Core.call("seal", ["markdown": text]) : text
                try await Core.run("write", ["path": to, "content": body])
            }
            func shelve(_ text: String) async throws {
                if locked { try await beside(text) } else { try await Core.run("snapshot_now", ["path": path, "content": text]) }
            }
            switch verdict {
            case .keepCurrent: for o in others { try await shelve(o.text) }
            case .keepBoth: for o in others { try await beside(o.text) }
            case .use(let r):
                try await shelve(current)
                for o in others where o.id != r.id { try await shelve(o.text) }
                save(path, markdown: r.text)
                await settled(path)
                // 选中的这份也要确认真的写进文件了，系统那边才能放手
                let disk: String = try await Core.call("read", ["path": path])
                let wrote: String = locked ? try await Core.call("unseal", ["envelope": disk]) : disk
                guard wrote == r.text else { throw CoreError("没能换成另一份，两份都还在") }
            }
            // 前面都存好了，才告诉系统处理完了：它会把另外的版本删掉
            let url = root.appendingPathComponent(path)
            try await Task.detached {
                for v in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] { v.isResolved = true }
                try NSFileVersion.removeOtherVersionsOfItem(at: url)
            }.value
            conflicts.remove(path)
            #if DEBUG
            fakeRivals[path] = nil
            #endif
            await rescan()
        } catch { problem = error.localizedDescription }
    }

    // MARK: 加密笔记

    /// 解锁后的明文，只在内存里
    private var plain: [String: String] = [:]
    private(set) var unlocked = false
    private(set) var hasPassword = false
    private(set) var passwordHint: String?

    private func refreshLock() async {
        do {
            let s: LockStatus = try await Core.call("lock_status")
            (hasPassword, unlocked, passwordHint) = (s.configured, s.unlocked, s.hint)
        } catch { problem = error.localizedDescription }
    }

    /// 密码不对返回 false。输错五次以后要等一会儿，每错一次翻倍
    func unlock(_ password: String) async throws -> Bool {
        let d = UserDefaults.standard
        let wait = d.double(forKey: "lock.until") - Date.now.timeIntervalSince1970
        if wait > 0 { throw CoreError(String(localized: "输错太多次，\(Int(wait.rounded(.up))) 秒后再试")) }
        let ok: Bool = try await Core.call("lock_unlock", ["password": password])
        let fails = ok ? 0 : d.integer(forKey: "lock.fails") + 1
        d.set(fails, forKey: "lock.fails")
        if fails >= 5 { d.set(Date.now.timeIntervalSince1970 + min(3600, 30 * pow(2, Double(fails - 5))), forKey: "lock.until") }
        unlocked = ok
        return ok
    }

    /// 第一次设密码，返回恢复密钥
    func setPassword(_ password: String, hint: String) async throws -> String {
        let key: String = try await Core.call("lock_setup", ["password": password, "hint": hint])
        await refreshLock()
        return key
    }

    /// 解开一篇给编辑器看
    func reveal(_ path: String) async throws {
        guard let raw = contents[path], raw.contains(NoteText.lockedMark), plain[path] == nil else { return }
        plain[path] = try await Core.call("unseal", ["envelope": raw]) as String
    }

    /// 上锁之前要先让编辑器把没交的改动交过来（`EditorHost.flushAndWait`）
    func lock() async {
        guard unlocked else { return }
        // 等正在写的加密笔记写完：锁了就没有密钥可写
        for _ in 0..<50 where saving.keys.contains(where: { plain[$0] != nil }) { try? await Task.sleep(for: .milliseconds(100)) }
        plain = [:]
        unlocked = false
        try? await Core.run("lock_lock")
    }

    /// 加密一篇普通笔记（要先解锁）
    func encrypt(_ path: String) async {
        guard let text = contents[path], !text.contains(NoteText.lockedMark) else { return }
        plain[path] = text
        write(path) { try await Core.call("seal", ["markdown": text]) }
    }

    /// 取消加密（要先解锁）
    func decrypt(_ path: String) async {
        do {
            try await reveal(path)
            guard let text = plain[path] else { return }
            plain[path] = nil
            contents[path] = text
            write(path) { text }
        } catch { problem = error.localizedDescription }
    }
}
