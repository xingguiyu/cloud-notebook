import os
import SwiftUI
import UniformTypeIdentifiers
import WebKit

#if os(iOS)
typealias PlatformView = UIView
typealias PlatformRepresentable = UIViewRepresentable
#else
typealias PlatformView = NSView
typealias PlatformRepresentable = NSViewRepresentable
#endif

/// 编辑器本体：和桌面版同一个所见即所得的 Markdown 编辑器（网页）。
/// 整个应用只有一个，启动时就加载好，打开笔记只是换内容，所以不用等。
@MainActor
@Observable
final class EditorHost: NSObject, WKScriptMessageHandler {
    var pickingImage = false
    var askingLink = false
    var linkDraft = ""

    @ObservationIgnored weak var library: Library?
    @ObservationIgnored weak var settings: AppSettings?
    @ObservationIgnored private(set) lazy var view: EditorView = makeView()
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var wanted: (path: String, text: String, source: Bool)?
    @ObservationIgnored private var path: String?
    /// 编辑器里现在的内容（上次递进去的，或者它上次交出来的）
    @ObservationIgnored private var text: String?
    @ObservationIgnored private var source = false

    private func makeView() -> EditorView {
        let config = WKWebViewConfiguration()
        // 编辑器自己的文件从应用包里读；笔记里的图片从笔记库里读
        config.setURLSchemeHandler(FileSchemeHandler { Bundle.main.resourceURL?.appendingPathComponent("Editor") }, forURLScheme: "cnapp")
        config.setURLSchemeHandler(FileSchemeHandler(imagesOnly: true) { [weak self] in self?.library?.root }, forURLScheme: "vault")
        config.userContentController.add(self, name: "cn")
        // 编辑器里的几个词（代码块的「复制」等）跟着应用的语言
        config.userContentController.addUserScript(WKUserScript(source: "try { localStorage.setItem('lang', '\(Self.language)') } catch {}", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let v = EditorView(frame: .zero, configuration: config)
        v.navigationDelegate = self
        #if os(iOS)
        v.isOpaque = false
        v.backgroundColor = .clear
        v.scrollView.backgroundColor = .clear
        // 滚动在网页里面发生，外面这层不用再滚
        v.scrollView.isScrollEnabled = false
        v.scrollView.contentInsetAdjustmentBehavior = .never
        let bar = UIHostingController(rootView: KeyboardBar(editor: self))
        bar.view.backgroundColor = .clear
        bar.view.frame = CGRect(x: 0, y: 0, width: 320, height: 56)
        bar.view.autoresizingMask = .flexibleWidth
        bar.sizingOptions = []
        v.bar = bar.view
        v.barController = bar
        #else
        v.underPageBackgroundColor = .clear
        v.setValue(false, forKey: "drawsBackground")
        #endif
        #if DEBUG
        v.isInspectable = true
        #endif
        v.insetsChanged = { [weak self] in self?.sendInsets() }
        v.load(URLRequest(url: URL(string: "cnapp://localhost/apple/editor/index.html")!))
        return v
    }

    static let language = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? "zh" : "en"

    func applySettings() { if ready, let s = settings { js("setPrefs", s.editorPrefs) } }

    /// 导出用的完整网页
    func html(_ path: String, _ text: String, title: String, template: String, inline: Bool) async throws -> String {
        let r = try await view.callAsyncJavaScript("return await window.cnEditor.html(p, md, title, template, inline)", arguments: ["p": path, "md": text, "title": title, "template": template, "inline": inline], contentWorld: .page)
        guard let s = r as? String else { throw CoreError("没能排好版") }
        return s
    }

    /// 图片改写成 `assets/文件名` 的正文，和要带上的图片
    func bundle(_ path: String, _ text: String) async throws -> (String, [(src: String, name: String)]) {
        let r = try await view.callAsyncJavaScript("return window.cnEditor.bundle(p, md)", arguments: ["p": path, "md": text], contentWorld: .page) as? [String: Any]
        guard let md = r?["markdown"] as? String, let files = r?["files"] as? [[String: String]] else { throw CoreError("没能整理好图片") }
        return (md, files.compactMap { f in f["src"].flatMap { s in f["name"].map { (s, $0) } } })
    }

    /// 界面想让编辑器显示哪一篇、什么内容
    func show(_ path: String, _ text: String, source: Bool) {
        wanted = (path, text, source)
        apply()
    }

    private func apply() {
        guard ready, let w = wanted else { return }
        if w.path != path || w.text != text {
            // 换到另一篇时，网页那边会先把上一篇没交的改动交出来
            (path, text) = (w.path, w.text)
            js("load", w.path, w.text)
        }
        if w.source != source {
            source = w.source
            js("setSource", w.source)
        }
    }

    func flush() { if ready { js("flush") } }

    /// 让编辑器交稿，并等稿子到手（网页发的消息先于这次调用的返回送达）
    func flushAndWait() async {
        if ready { _ = try? await view.evaluateJavaScript("window.cnEditor.flush(); 0") }
    }
    func exec(_ command: String) { js("exec", command) }

    func insertText(_ markdown: String) { js("insert", markdown) }

    func insertLink() {
        let s = linkDraft.trimmingCharacters(in: .whitespaces)
        if !s.isEmpty { js("link", s.contains(":") ? s : "https://" + s) }
    }

    func insertImage(_ data: Data, into note: String) async throws {
        var (data, ext) = (data, Self.imageType(data))
        #if os(iOS)
        // HEIC 这类别的地方打不开的格式转成 JPEG
        if ext == nil, let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.88) { (data, ext) = (jpeg, "jpg") }
        #endif
        guard let ext else { throw CoreError("不支持这种图片格式") }
        let rel = try await Core.saveImage(note: note, ext: ext, data: data)
        // 存图片这会儿用户可能已经换到别的笔记了
        if path == note { js("insert", "![](\(rel))") }
    }

    private static func imageType(_ d: Data) -> String? {
        if d.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if d.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if d.starts(with: Array("GIF8".utf8)) { return "gif" }
        if d.count > 12, d.starts(with: Array("RIFF".utf8)), d[d.startIndex + 8 ..< d.startIndex + 12].elementsEqual(Array("WEBP".utf8)) { return "webp" }
        return nil
    }

    func hideKeyboard() {
        #if os(iOS)
        view.endEditing(true)
        #endif
    }

    private func sendInsets() {
        guard ready else { return }
        let i = view.safeAreaInsets
        js("insets", Double(i.top), Double(i.right), Double(i.bottom), Double(i.left))
    }

    /// 调用网页里的 `cnEditor.<name>(…)`，参数走 JSON，不拼进代码里
    private func js(_ name: String, _ args: Any...) {
        guard let data = try? JSONSerialization.data(withJSONObject: args) else { return }
        view.evaluateJavaScript("window.cnEditor.\(name)(...\(String(decoding: data, as: UTF8.self)))")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        switch kind {
        case "ready":
            ready = true
            (path, text, source) = (nil, nil, false)
            applySettings()
            sendInsets()
            apply()
        case "change":
            guard let p = body["path"] as? String, let md = body["markdown"] as? String else { return }
            if p == path { text = md }
            library?.save(p, markdown: md)
        case "error":
            Logger(subsystem: "com.qxsclass.cloudnotebook", category: "editor").error("\(body["message"] as? String ?? "", privacy: .public)")
            #if DEBUG
            print("编辑器出错：", body["message"] as? String ?? "")
            #endif
        case "open-url":
            if let s = body["url"] as? String, let url = URL(string: s), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                #if os(iOS)
                UIApplication.shared.open(url)
                #else
                NSWorkspace.shared.open(url)
                #endif
            }
        case "invoke":
            guard let id = body["id"] as? Int else { return }
            let args = body["args"] as? [String: Any] ?? [:]
            // 网页能要求做的只有这一件：把粘贴的图片存下来
            if body["cmd"] as? String == "vault_save_image", let b64 = args["base64"] as? String, let data = Data(base64Encoded: b64),
               let note = (args["x-note"] as? String)?.removingPercentEncoding, let ext = args["x-ext"] as? String {
                Task {
                    do { reply(id, true, try await Core.saveImage(note: note, ext: ext, data: data)) } catch { reply(id, false, error.localizedDescription) }
                }
            } else {
                reply(id, false, "not supported")
            }
        default: break
        }
    }

    private func reply(_ id: Int, _ ok: Bool, _ value: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [id, ok, value] as [Any]) else { return }
        view.evaluateJavaScript("window.__cnReply(...\(String(decoding: data, as: UTF8.self)))")
    }
}

extension EditorHost: WKNavigationDelegate {
    /// 这个网页视图只显示编辑器自己，任何跳转都不跟
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url?.scheme == "cnapp" ? .allow : .cancel
    }

    /// 系统在内存紧张时会杀掉网页进程：重新加载，内容从笔记库里再递一次
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        webView.reload()
    }
}

/// 把系统给网页加的那条「上一个 / 下一个 / 完成」换成我们的格式工具栏
final class EditorView: WKWebView {
    var insetsChanged: (() -> Void)?
    #if os(iOS)
    var bar: UIView?
    var barController: UIViewController?
    override var inputAccessoryView: UIView? { bar }
    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        insetsChanged?()
    }
    #else
    private var last = NSEdgeInsets()
    override func layout() {
        super.layout()
        let i = safeAreaInsets
        if i.top != last.top || i.left != last.left || i.right != last.right || i.bottom != last.bottom { last = i; insetsChanged?() }
    }
    #endif
}

/// 把那个唯一的编辑器放进当前界面里
struct EditorWebView: PlatformRepresentable {
    @Environment(EditorHost.self) private var host
    let path: String
    let text: String
    let source: Bool

    final class Holder: PlatformView {}
    final class Coordinator { var host: EditorHost? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    private func make(_ c: Coordinator) -> Holder {
        c.host = host
        let h = Holder()
        attach(h)
        return h
    }

    private func attach(_ holder: Holder) {
        if host.view.superview !== holder {
            host.view.frame = holder.bounds
            #if os(iOS)
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            #else
            host.view.autoresizingMask = [.width, .height]
            #endif
            holder.addSubview(host.view)
        }
        host.show(path, text, source: source)
    }

    private static func leave(_ holder: Holder, _ c: Coordinator) {
        // 离开这篇笔记前把最后几个字存下来
        if c.host?.view.superview === holder { c.host?.flush() }
    }

    #if os(iOS)
    func makeUIView(context: Context) -> Holder { make(context.coordinator) }
    func updateUIView(_ v: Holder, context: Context) { attach(v) }
    static func dismantleUIView(_ v: Holder, coordinator: Coordinator) { leave(v, coordinator) }
    #else
    func makeNSView(context: Context) -> Holder { make(context.coordinator) }
    func updateNSView(_ v: Holder, context: Context) { attach(v) }
    static func dismantleNSView(_ v: Holder, coordinator: Coordinator) { leave(v, coordinator) }
    #endif
}

/// 把一个自定义协议映射到一个文件夹：`协议://localhost/相对路径` → 文件夹里的那个文件。
/// 路径里不许有 `..` 和隐藏文件，读不到就答 404。文件在后台读，iCloud 上的图片可能要等下载。
final class FileSchemeHandler: NSObject, WKURLSchemeHandler {
    private let base: @MainActor () -> URL?
    private let imagesOnly: Bool
    /// 还没答复完的请求；网页取消了的就不能再答，否则会崩
    private var active: Set<ObjectIdentifier> = []

    init(imagesOnly: Bool = false, base: @escaping @MainActor () -> URL?) {
        self.imagesOnly = imagesOnly
        self.base = base
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        active.insert(id)
        let url = task.request.url!
        let root = MainActor.assumeIsolated { base() }
        // 网页用 encodeURIComponent 编码整条路径，所以斜杠也是转义过的
        let parts = url.path(percentEncoded: true).split(separator: "/").joined(separator: "/").removingPercentEncoding?.split(separator: "/").map(String.init) ?? []
        let file = root.flatMap { r in parts.isEmpty || parts.contains { $0.hasPrefix(".") } ? nil : parts.reduce(r) { $0.appendingPathComponent($1) } }
        let type = file.flatMap { UTType(filenameExtension: $0.pathExtension) }
        let allowed = file != nil && (!imagesOnly || type?.conforms(to: .image) == true)
        Task { @MainActor in
            let data = allowed ? await Task.detached { try? Data(contentsOf: file!) }.value : nil
            guard self.active.remove(id) != nil else { return }
            let headers = [
                "Content-Type": type?.preferredMIMEType ?? "application/octet-stream",
                "Content-Length": "\(data?.count ?? 0)",
                "X-Content-Type-Options": "nosniff",
                // 导出成单个网页时，编辑器要用脚本把图片读出来内嵌进去
                "Access-Control-Allow-Origin": "cnapp://localhost",
            ]
            task.didReceive(HTTPURLResponse(url: url, statusCode: data == nil ? 404 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(data ?? Data())
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { active.remove(ObjectIdentifier(task)) }
}
