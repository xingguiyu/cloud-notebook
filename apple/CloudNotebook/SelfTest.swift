#if DEBUG
import PDFKit
import SwiftUI
import WebKit

/// 开发版自测：`CN_ROOT=<测试文件夹> CN_SELFTEST=1` 启动时，在真的应用里把主要流程走一遍，结果打到标准输出。
/// 会新建、改动、删除笔记，所以必须指定了测试文件夹才跑。
@MainActor
enum SelfTest {
    #if os(macOS)
    /// `CN_SELFTEST=run CN_REPO=<测试仓库>`：真的启动 Claude Code 和 Codex 走一遍，会用掉一点额度，所以单独跑
    static func engines(_ runner: Runner, _ library: Library, show: (String) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        guard env["CN_ROOT"] != nil, env["CN_SELFTEST"] == "run", let repo = env["CN_REPO"] else { return }
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print(ok ? "ok   " : "FAIL ", name, ok ? "" : detail) }
        func until(_ seconds: Int, _ f: () async -> Bool) async -> Bool {
            for _ in 0..<seconds { if await f() { return true }; try? await Task.sleep(for: .seconds(1)) }
            return false
        }
        func read(_ p: String) async -> TaskDetail? { try? await Core.call("task_read", ["path": p]) }
        do {
            let a: String = try await Core.call("task_new", ["folder": "工作", "title": "写问候语", "brief": "先用 ask_question 问用户（me）：称呼用「你」还是「您」？得到答复后，把一句问候写进项目根目录的 hello.txt，然后交付。", "assignee": "claude"])
            do { try await runner.start(a, .claude, .edit); check("没绑定时不启动", false) } catch { check("没绑定时不启动", true) }
            let _: [String: JSONAny] = try await Core.call("docs_bind", ["folder": "工作", "dir": repo])
            await library.rescan()
            show(a)
            try await runner.start(a, .claude, .edit)
            check("启动后显示在跑", runner.runs[a]?.live == true)
            let b: String = try await Core.call("task_new", ["folder": "工作", "title": "数文件", "brief": "数一下项目根目录有几个文件，交付数字。不要改文件。", "assignee": "codex"])
            do { try await runner.start(b, .codex, .edit); check("同一目录不让两个一起改", false) } catch { check("同一目录不让两个一起改", true) }
            try await runner.start(b, .codex, .look)
            check("Claude 停下来问我", await until(150) { await read(a)?.state == "waiting" && runner.runs[a]?.live == false }, runner.runs[a]?.problem ?? "")
            let first = runner.runs[a]?.id
            let _: TaskDetail = try await Core.call("task_say", ["path": a, "text": "用「您」"])
            check("回复后自动接着做", await until(30) { runner.runs[a]?.id != first && runner.runs[a]?.live == true })
            check("Claude 交付", await until(150) { await read(a)?.state == "review" && runner.runs[a]?.live == false }, runner.runs[a]?.problem ?? "")
            let hello = (try? String(contentsOfFile: repo + "/hello.txt", encoding: .utf8)) ?? ""
            check("按答复写了文件", hello.contains("您"), hello)
            check("Codex 交付", await until(120) { await read(b)?.state == "review" && runner.runs[b]?.live == false }, runner.runs[b]?.problem ?? "")
            let c: String = try await Core.call("task_new", ["folder": "工作", "title": "停", "brief": "把 1 到 500 的英文数词逐个写出来再交付。", "assignee": "claude"])
            try await runner.start(c, .claude, .look)
            try? await Task.sleep(for: .seconds(6))
            runner.stop(c)
            check("能停下来", await until(12) { runner.runs[c]?.live == false } && !runner.follows(c))
            for r in runner.runs.values { print("--- \(r.task) \(r.engine) \(r.problem ?? "正常")"); for l in r.lines { print("  ", l.text.prefix(160).replacing("\n", with: " ")) } }
        } catch { check("启动 AI", false, error.localizedDescription) }
        print("自测结束")
    }
    private struct JSONAny: Decodable { init(from decoder: Decoder) throws {} }
    #endif

    /// `CN_ROOT=auto`：在临时目录里现建一个测试库（真机上用）
    nonisolated static func root(_ value: String) -> URL {
        guard value == "auto" else { return URL(fileURLWithPath: value) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cn-selftest")
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        for d in ["工作/assets", "读书", ".cloudnotebook"] { try? fm.createDirectory(at: dir.appendingPathComponent(d), withIntermediateDirectories: true) }
        // 600×200 的一张 PNG 在测试里要现画，这里只放文字
        let files = [
            "工作/季度计划.md": "# 季度计划\n\n这一季要做完的三件事：**发布 iPhone 版**、整理使用指南、把同步做稳。\n\n## 时间表\n\n- [x] 第一周：适配折叠屏\n- [ ] 第二周：真机测试\n\n![图](assets/1.png)\n\n" + (1...12).map { "第 \($0) 段：好的设计让人不需要说明书。推还是拉，看一眼就应该知道。" }.joined(separator: "\n\n") + "\n\n#工作 #计划\n",
            "读书/设计心理学.md": "# 设计心理学\n\n好的设计让人不需要说明书。\n\n#读书\n",
            "随手记.md": "# &#x20;随手记\n\n买牛奶、取快递。\n",
            ".cloudnotebook/meta.json": "{\"pinned\":[\"随手记.md\"],\"order\":[\"a\"],\"other\":1}",
        ]
        for (p, t) in files { try? t.write(to: dir.appendingPathComponent(p), atomically: true, encoding: .utf8) }
        #if os(iOS)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 200), format: format).pngData { c in UIColor.systemBlue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 200)) }
        try? png.write(to: dir.appendingPathComponent("工作/assets/1.png"))
        #endif
        return dir
    }

    private static func hasBlue(_ image: CGImage) -> Bool {
        let (w, h) = (image.width, image.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return stride(from: 0, to: px.count, by: 4).filter { px[$0 + 2] > 180 && px[$0] < 120 }.count > 500
    }

    /// 往空的证件夹里放几个假条目
    static func fill(_ safe: Safe) async throws {
        _ = try await safe.setup("correct horse", hint: "")
        await safe.refresh()
        let soon = Calendar.current.date(byAdding: .day, value: 30, to: .now)!.formatted(.iso8601.year().month().day())
        var id = SafeItem(type: "idcard")
        for (k, v) in ["name": "张三", "number": "110101199001011234", "gender": "男", "ethnicity": "汉", "birth": "1990-01-01", "address": "测试市测试区测试路 1 号", "expires": soon] { id[k] = v }
        id.title = "张三的身份证"
        #if os(iOS)
        let card = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 404)).jpegData(withCompressionQuality: 0.8) { c in UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 640, height: 404)) }
        #else
        let card = Data("不是真的图片".utf8)
        #endif
        id.files = [try await safe.attach(card, name: "正面.jpg", mime: "image/jpeg", slot: "人像面")]
        try await safe.save(id)
        var bank = SafeItem(type: "bankcard")
        (bank["bank"], bank["number"]) = ("招商银行", "6225 0000 0000 4321")
        bank.title = bank.autoTitle
        try await safe.save(bank)
        var pass = SafeItem(type: "passport")
        (pass["name"], pass["number"], pass["expires"]) = ("张三", "E00000000", "2020-01-01")
        pass.title = "旧护照"
        try await safe.save(pass)
        // 带一个这一版不认识的字段，模拟更新的桌面版写的条目
        let login = #"{"id":"t-login","type":"login","title":"示例网站","category":"","fields":{"url":"example.com","username":"me@example.com","password":"p@ss","totp":"GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"},"extra":[],"files":[],"notes":"","future":"留着"}"#
        try await safe.save(JSONDecoder().decode(SafeItem.self, from: Data(login.utf8)))
    }

    /// 把应用自己的窗口截成图，存在临时目录，从电脑上取回来看
    static func shot(_ name: String) {
        #if os(iOS)
        guard let window = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try? image.pngData()?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("shot-\(name).png"))
        print("截图", name, window.bounds.size, "安全区", window.safeAreaInsets)
        #endif
    }

    static func run(_ library: Library, _ editor: EditorHost, _ safe: Safe, open: @escaping (String?) -> Void, safe show: @escaping (String?) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        guard env["CN_ROOT"] != nil, env["CN_SELFTEST"] != nil, env["CN_SELFTEST"] != "run", let root = library.root else { return }
        // 打一行就马上送出去，电脑那边要跟着它的进度截图
        setvbuf(stdout, nil, _IONBF, 0)
        /// 先等一小会儿，再等保存都写完：机器忙的时候固定时长不够
        func wait(_ s: Double = 1.5) async {
            try? await Task.sleep(for: .seconds(s))
            for _ in 0..<300 where library.writing { try? await Task.sleep(for: .milliseconds(100)) }
        }
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print(ok ? "ok   " : "FAIL ", name, ok ? "" : detail) }
        func disk(_ p: String) -> String { (try? String(contentsOf: root.appendingPathComponent(p), encoding: .utf8)) ?? "<没有文件>" }
        func js(_ code: String) async -> String { String(describing: (try? await editor.view.evaluateJavaScript(code)) ?? "nil") }

        // 只看版面：`CN_SELFTEST=layout` 按手机现在的拿法截两张就结束
        #if os(iOS)
        if env["CN_SELFTEST"] == "layout" {
            // 应用不能自己转 Duo 的屏幕：手机现在怎么拿着就截什么样
            open(nil)
            await wait(2)
            shot("now-list")
            open(library.notes.first { $0.title == "季度计划" }?.path)
            await wait(3)
            shot("now-editor")
            open(nil)
            show(nil)
            await wait(2)
            shot("now-gate")
            try? await fill(safe)
            await wait(2)
            shot("now-safe")
            show(safe.items.first { $0.type == "idcard" }?.id)
            await wait(2)
            shot("now-item")
            // 设置页放进一个临时的窗口里截
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene, let settings = editor.settings {
                let w = UIWindow(windowScene: scene)
                w.rootViewController = UIHostingController(rootView: NavigationStack { SettingsView() }.environment(settings).environment(library).environment(safe))
                w.isHidden = false
                await wait(2)
                let image = UIGraphicsImageRenderer(bounds: w.bounds).image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
                try? image.pngData()?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("shot-now-settings.png"))
                print("截图 now-settings")
            }
            return print("自测结束")
        }
        #endif

        guard let first = library.notes.first(where: { $0.title == "季度计划" })?.path else { return print("FAIL  测试库里没有「季度计划」") }
        await wait()
        shot("list")
        let before = disk(first)
        open(first)
        // 冷启动时编辑器加载要多久说不准：等图片出来，最多二十秒
        for _ in 0..<40 {
            if await js("[...document.images].filter(i => i.naturalWidth === 600).length") == "1" { break }
            await wait(0.5)
        }
        check("编辑器显示正文", await js("document.body.innerText").contains("适配折叠屏"))
        check("图片显示出来", await js("[...document.images].filter(i => i.naturalWidth === 600).length") != "0", await js("[...document.images].map(i => i.src + ' ' + i.naturalWidth).join()"))
        shot("editor")
        #if os(iOS)
        // 键盘上方的格式工具栏
        _ = try? await editor.view.evaluateJavaScript("document.querySelector('.ProseMirror').focus()")
        editor.view.becomeFirstResponder()
        await wait(2)
        shot("keyboard")
        // 键盘不在应用自己的窗口里，留几秒给电脑上截整个屏幕
        await wait(4)
        editor.hideKeyboard()
        await wait(0.5)
        #endif
        check("只是打开，不改文件", disk(first) == before)
        editor.insertText("自测插入")
        await wait()
        check("改动存进文件", disk(first).contains("自测插入"), disk(first))

        let other = library.notes.first { $0.title == "设计心理学" }!.path
        let otherBefore = disk(other)
        editor.insertText("换走之前")
        open(other)
        await wait()
        check("换笔记时上一篇没交的改动不丢", disk(first).contains("换走之前"))
        check("换笔记不会写错文件", disk(other) == otherBefore, disk(other))

        // 别的设备改了正打开的这篇
        try? (otherBefore + "\n外部改动\n").write(to: root.appendingPathComponent(other), atomically: true, encoding: .utf8)
        await library.rescan()
        await wait()
        check("外部改动显示到编辑器", await js("document.body.innerText").contains("外部改动"))

        let new = library.create(in: .folder("工作"))
        open(new)
        await wait()
        library.save(new, markdown: "# 新的/标题\n\n正文\n")
        await wait(0.5)
        open(nil)
        await wait(3)
        check("离开时按标题改名", disk("工作/新的 标题.md").contains("正文"), library.notes.map(\.path).joined(separator: ", "))

        let front = "---\nstatus: draft\n---\n\n# 带头部\n\n正文\n"
        try? front.write(to: root.appendingPathComponent("带头部.md"), atomically: true, encoding: .utf8)
        await library.rescan()
        open("带头部.md")
        await wait()
        check("头部信息不显示在编辑器里", await !js("document.body.innerText").contains("status"))
        editor.insertText("加一句")
        await wait()
        check("改正文不动头部信息", disk("带头部.md").hasPrefix("---\nstatus: draft\n---\n") && disk("带头部.md").contains("加一句"), disk("带头部.md"))

        library.togglePin(first)
        await wait()
        check("置顶写进 meta.json，别的设置还在", disk(".cloudnotebook/meta.json").contains("季度计划") && disk(".cloudnotebook/meta.json").contains("other"), disk(".cloudnotebook/meta.json"))
        check("置顶的排在前面", library.notes.prefix(2).contains { $0.path == first })
        let free = library.notes.filter { !$0.pinned }
        library.reorder(library.notes, from: [library.notes.count - 1], to: library.notes.count - free.count)
        await wait()
        await library.rescan()
        check("拖动后按手动顺序排", library.sort == .manual && library.notes.filter { !$0.pinned }.map(\.path) == [free.last!.path] + free.dropLast().map(\.path), library.notes.map(\.path).joined(separator: ", "))
        check("顺序写进 meta.json", disk(".cloudnotebook/meta.json").contains("\"order\""))
        library.reorder(library.notes, from: [0], to: library.notes.count)
        check("置顶的拖不出置顶区", library.notes.prefix(2).allSatisfy(\.pinned))
        await wait()
        library.sort = .modified
        check("搜得到正文", await library.find("外部改动").contains(other))

        do {
            let key = try await library.setPassword("correct horse", hint: "")
            check("给出恢复密钥", key.count == 32, key)
            await library.encrypt(other)
            open(other)
            await wait(3)
            check("加密后文件里没有正文", disk(other).contains(NoteText.lockedMark) && !disk(other).contains("说明书"))
            check("解锁状态下能看", await js("document.body.innerText").contains("说明书"))
            editor.insertText("密文里的字")
            await wait(2)
            await library.rescan()
            check("加密笔记的改动存了、没漏明文", library.text(other)?.contains("密文里的字") == true && !disk(other).contains("密文里的字"))
            check("搜索里搜不到加密内容", await !library.find("外部改动").contains(other))
            editor.insertText("上锁前一刻")
            await editor.flushAndWait()
            await library.lock()
            check("上锁后看不到", library.text(other) == nil && !library.unlocked)
            check("错的密码打不开", try await !library.unlock("wrong password"))
            check("对的密码能打开", try await library.unlock("correct horse"))
            try await library.reveal(other)
            check("解开后内容完整", library.text(other)?.contains("上锁前一刻") == true)
            await library.decrypt(other)
            await wait()
            check("取消加密", disk(other).contains("密文里的字"))
        } catch { check("加密流程", false, error.localizedDescription) }

        do {
            // 还没存完就移动：旧的位置不能又冒出一份来
            await library.encrypt(other)
            let m = await library.move(other, to: "工作")
            await wait()
            check("没存完就移动，只有一份", disk(other) == "<没有文件>" && disk(m).contains(NoteText.lockedMark), m)
            await library.decrypt(m)
            let home = await library.move(m, to: "读书")
            await wait()
            check("移回来也只有一份", home == other && disk(m) == "<没有文件>" && disk(other).contains("说明书"), home)
        }

        await library.trash(other)
        let item = await library.trashed().first { $0.path == other }
        check("删除进回收站", item != nil && !library.notes.contains { $0.path == other })
        if let item { await library.restore(item) }
        check("从回收站恢复", library.notes.contains { $0.path == other })
        do {
            // 项目文档的状态
            let p = "读书/设计心理学.md"
            let was = disk(p)
            await library.mark(p, .superseded)
            await wait()
            check("标记文档状态", disk(p).contains("status: superseded") && library.note(p)?.status == .superseded && library.note(p)?.title == "设计心理学")
            await library.mark(p, .current)
            await library.mark(p, nil)
            await wait()
            check("清除文档状态后正文不变", disk(p) == was && library.note(p)?.status == nil)
        }

        do {
            // AI 任务
            let path: String = try await Core.call("task_new", ["folder": "工作", "title": "画新图标", "brief": "三个尺寸，**不要**渐变。", "assignee": "codex"])
            await library.rescan()
            let t = library.note(path)
            check("新建任务", t?.task?.id == "T-001" && t?.task?.state == .todo && t?.task?.assignee == "codex" && library.list(.tasks).count == 1, path)
            // 模拟另一台设备上多出来的一条
            let here = disk(path)
            let there = here + "\n### 2026-12-16 10:00:00 · codex · progress\n\n画好了草稿\n"
            let _: TaskDetail = try await Core.call("task_say", ["path": path, "text": "先给我看草稿"])
            let merged: Bool = try await Core.call("task_merge", ["path": path, "other": there])
            let d: TaskDetail = try await Core.call("task_read", ["path": path])
            check("两边写的都在", merged && Set(d.log.map(\.by)) == ["me", "codex"] && d.brief.contains("三个尺寸"), "\(d.log)")
            open(path)
            await wait(2)
            let shown = await js("document.body.innerText")
            check("任务不进编辑器", !shown.contains("画好了草稿"))
            let _: TaskDetail = try await Core.call("task_decide", ["path": path, "state": "review"])
            await library.rescan()
            check("轮到我时列表知道", library.note(path)?.task?.myTurn == true)
        } catch { check("AI 任务", false, error.localizedDescription) }

        do {
            // 历史版本
            let p = "随手记.md"
            let was = disk(p)
            library.save(p, markdown: "# 随手记\n\n改过了\n")
            await wait()
            let v = await library.history(p)
            check("改动留下历史版本", v.count == 1, "\(v.count)")
            guard !v.isEmpty else { print("自测结束"); return }
            let d = DiffView.compare("甲\n乙\n丙", "甲\n丁\n丙")
            check("逐行对比", d.map(\.text) == ["甲", "乙", "丁", "丙"] && d[1].kind == .removed && d[2].kind == .added, "\(d)")
            let moved = await library.move(p, to: "读书")
            check("移动后历史还在", await library.history(moved).count == 1)
            await library.restoreVersion(moved, v[0].id)
            check("恢复旧版本", disk(moved) == was && library.text(moved) == was)
            let back = await library.history(moved)
            let kept = await library.historyText(moved, back[0].id) ?? ""
            check("恢复前的内容也留着", back.count == 2 && kept.contains("改过了"), "\(back.count)")

            // 两台设备同时改
            func rival(_ t: String) -> [Library.Rival] { [.init(id: 0, device: "另一台", date: .now, text: t)] }
            library.fakeRivals[moved] = rival("# 随手记\n\n另一台写的\n")
            await library.rescan()
            check("列表标出冲突", library.note(moved)?.conflicted == true)
            await library.settle(moved, .use(library.fakeRivals[moved]![0]))
            check("用另一份", disk(moved).contains("另一台写的") && library.note(moved)?.conflicted == false)
            var all = ""
            for h in await library.history(moved) { all += await library.historyText(moved, h.id) ?? "" }
            check("没选的进历史", all.contains("买牛奶"))
            library.fakeRivals[moved] = rival("第三份内容")
            await library.settle(moved, .keepCurrent)
            let latest = await library.history(moved)[0].id
            let third = await library.historyText(moved, latest)
            check("用现在这份，另一份进历史", disk(moved).contains("另一台写的") && third == "第三份内容")
            library.fakeRivals[moved] = rival("第四份内容")
            await library.settle(moved, .keepBoth)
            check("两份都留", disk("读书/随手记 2.md") == "第四份内容" && disk(moved).contains("另一台写的"))
        }

        do {
            open(first)
            await wait(1)
            let text = library.text(first) ?? ""
            func make(_ f: ExportFormat) async throws -> URL { try await Exporter.make(f, path: first, text: text, library: library, editor: editor, template: "clean") }
            let md = try await make(.markdown)
            check("导出 Markdown", (try? String(contentsOf: md, encoding: .utf8)) == text && md.lastPathComponent == "季度计划.md" || md.pathExtension == "md", md.lastPathComponent)
            let html = try String(contentsOf: try await make(.html), encoding: .utf8)
            check("导出网页，图片内嵌", html.contains("data:image/png;base64,") && html.contains("适配折叠屏") && !html.contains("vault://"))
            let pdf = PDFDocument(url: try await make(.pdf))
            check("导出 PDF，文字可搜索", (pdf?.pageCount ?? 0) >= 1 && pdf?.string?.contains("适配折叠屏") == true, "页数 \(pdf?.pageCount ?? -1) \(pdf?.string?.prefix(80) ?? "")")
            check("PDF 是 A4", pdf?.page(at: 0).map { abs($0.bounds(for: .mediaBox).width - 595) < 2 } == true, "\(String(describing: pdf?.page(at: 0)?.bounds(for: .mediaBox)))")
            // 图片画出来了没有：第一页里要有一块测试图的蓝色
            if let page = pdf?.page(at: 0) {
                let t = page.thumbnail(of: CGSize(width: 300, height: 424), for: .mediaBox)
                #if os(macOS)
                let cg = t.cgImage(forProposedRect: nil, context: nil, hints: nil)
                #else
                let cg = t.cgImage
                #endif
                check("PDF 里有图片", cg.map(hasBlue) == true)
                if let out = env["CN_SNAPSHOT"] { try? pdf?.dataRepresentation()?.write(to: URL(fileURLWithPath: out + ".pdf")) }
            }
            let zip = try await make(.zip)
            let zipped = try Data(contentsOf: zip)
            check("导出压缩包，带图片", zipped.starts(with: [0x50, 0x4B]) && zipped.range(of: Data("assets/1.png".utf8)) != nil && zipped.range(of: Data(".md".utf8)) != nil)
            Exporter.clean()
            check("导出的临时文件清掉了", !FileManager.default.fileExists(atPath: zip.path))
            check("导出不改原文", library.text(first) == text)
            let size = editor.settings?.fontSize ?? 16
            editor.settings?.fontSize = 21
            await wait(0.5)
            check("字号设置传到编辑器", await js("getComputedStyle(document.documentElement).getPropertyValue('--doc-size')") == "21px")
            editor.settings?.fontSize = size
        } catch { check("导出", false, error.localizedDescription) }

        do {
            await safe.refresh()
            check("新笔记库里证件夹是没设置的", safe.phase == .setup)
            try await fill(safe)
            let id = safe.items.first { $0.type == "idcard" }!
            check("条目存好、自动起名", safe.items.count == 4 && safe.items.contains { $0.title == "招商银行 •••• 4321" }, safe.items.map(\.title).joined(separator: ", "))
            check("过期和快到期", id.expiry == .soon && safe.items.first { $0.type == "passport" }?.expiry == .expired)
            let dir = root.appendingPathComponent(".cloudnotebook/safe/items")
            let raw = (try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)).compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
            check("磁盘上没有明文", !raw.contains("张三") && !raw.contains("110101") && raw.contains("data"))
            check("附件解得开", try await Core.safeFile(id.files[0].id).count == id.files[0].size)
            let login = safe.items.first { $0.type == "login" }!
            check("不认识的字段不丢", (login.any as? [String: Any])?["future"] as? String == "留着", "\(login.any)")
            check("验证码算法（RFC 6238）", TOTP.code("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", at: Date(timeIntervalSince1970: 59))?.code == "287082")
            show(id.id)
            await wait()
            shot("safe")
            await safe.lock()
            check("上锁后内存里清空", safe.items.isEmpty && safe.phase == .locked)
            check("上锁后附件解不开", (try? await Core.safeFile(id.files[0].id)) == nil)
            check("错的主密码打不开", (try? await safe.unlock("wrong password")) == nil)
            try await safe.unlock("correct horse")
            check("重新解锁", safe.items.count == 4)
            await safe.delete(login)
            await safe.refresh()
            check("删除条目", safe.items.count == 3)
            check("证件夹没有报错", safe.problem == nil, safe.problem ?? "")
        } catch { check("证件夹流程", false, error.localizedDescription) }
        check("没有报错", library.problem == nil, library.problem ?? "")
        open(first)
        await wait(3)
        // 编辑器画出来的样子存成图（窗口被挡住时截窗口截不到网页内容）
        if let out = env["CN_SNAPSHOT"], let image = try? await editor.view.takeSnapshot(configuration: nil) {
            #if os(macOS)
            let png = image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
            #else
            let png = image.pngData()
            #endif
            try? png?.write(to: URL(fileURLWithPath: out))
        }
        print("安全区", await js("getComputedStyle(document.documentElement).getPropertyValue('--in-top')"), "页面", await js("innerWidth + 'x' + innerHeight"))
        print("自测结束")
    }
}
#endif
