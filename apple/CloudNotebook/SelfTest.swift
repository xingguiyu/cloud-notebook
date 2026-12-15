#if DEBUG
import SwiftUI
import WebKit

/// 开发版自测：`CN_ROOT=<测试文件夹> CN_SELFTEST=1` 启动时，在真的应用里把主要流程走一遍，结果打到标准输出。
/// 会新建、改动、删除笔记，所以必须指定了测试文件夹才跑。
@MainActor
enum SelfTest {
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

    /// 把应用自己的窗口截成图，存在临时目录，从电脑上取回来看
    static func shot(_ name: String) {
        #if os(iOS)
        guard let window = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try? image.pngData()?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("shot-\(name).png"))
        print("截图", name, window.bounds.size, "安全区", window.safeAreaInsets)
        #endif
    }

    static func run(_ library: Library, _ editor: EditorHost, open: @escaping (String?) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        guard env["CN_ROOT"] != nil, env["CN_SELFTEST"] != nil, let root = library.root else { return }
        // 打一行就马上送出去，电脑那边要跟着它的进度截图
        setvbuf(stdout, nil, _IONBF, 0)
        func wait(_ s: Double = 1.5) async { try? await Task.sleep(for: .seconds(s)) }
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
            return print("自测结束")
        }
        #endif

        guard let first = library.notes.first(where: { $0.title == "季度计划" })?.path else { return print("FAIL  测试库里没有「季度计划」") }
        await wait()
        shot("list")
        let before = disk(first)
        open(first)
        await wait(4)
        print("页面：", editor.view.url?.absoluteString ?? "无", await js("document.readyState + ' ' + document.documentElement.outerHTML.slice(0, 300) + ' cn=' + typeof window.cnEditor + ' size=' + innerWidth + 'x' + innerHeight"))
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

        await library.trash(other)
        let item = await library.trashed().first { $0.path == other }
        check("删除进回收站", item != nil && !library.notes.contains { $0.path == other })
        if let item { await library.restore(item) }
        check("从回收站恢复", library.notes.contains { $0.path == other })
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
