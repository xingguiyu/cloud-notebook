import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// 嵌入的编辑器。里面是和桌面版同一个所见即所得的 Markdown 编辑器（网页），
/// 原生这边负责把笔记内容递进去、把改动存回文件。
struct EditorWebView: UIViewRepresentable {
    @Environment(Library.self) private var library
    let path: String
    let source: Bool

    func makeCoordinator() -> Coordinator { Coordinator(library: library) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // 编辑器自己的文件从应用包里读；笔记里的图片从笔记库里读
        config.setURLSchemeHandler(FileSchemeHandler { Bundle.main.resourceURL?.appendingPathComponent("Editor") }, forURLScheme: "cnapp")
        let library = library
        config.setURLSchemeHandler(FileSchemeHandler { library.root }, forURLScheme: "vault")
        config.userContentController.add(context.coordinator, name: "cn")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        // 滚动在网页里面发生，外面这层不用再滚
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        view.isInspectable = true
        #endif
        context.coordinator.view = view
        context.coordinator.want(path: path, source: source)
        view.load(URLRequest(url: URL(string: "cnapp://localhost/apple/editor/index.html")!))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.want(path: path, source: source)
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        // 离开这篇笔记前把最后几个字存下来
        view.evaluateJavaScript("window.cnEditor && window.cnEditor.flush()")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "cn")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        let library: Library
        weak var view: WKWebView?
        private var ready = false
        private var wanted: (path: String, source: Bool)?
        private var loadedPath: String?
        private var loadedSource = false

        init(library: Library) { self.library = library }

        /// 外壳想让编辑器显示哪一篇、用哪种模式
        func want(path: String, source: Bool) {
            wanted = (path, source)
            apply()
        }

        private func apply() {
            guard ready, let view, let wanted else { return }
            if wanted.path != loadedPath {
                if loadedPath != nil { view.evaluateJavaScript("window.cnEditor.flush()") }
                loadedPath = wanted.path
                let args = [wanted.path, library.read(wanted.path)]
                if let data = try? JSONSerialization.data(withJSONObject: args), let json = String(data: data, encoding: .utf8) {
                    view.evaluateJavaScript("window.cnEditor.load(...\(json))")
                }
            }
            if wanted.source != loadedSource {
                loadedSource = wanted.source
                view.evaluateJavaScript("window.cnEditor.setSource(\(wanted.source))")
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
            switch kind {
            case "ready":
                ready = true
                apply()
            case "change":
                if let path = body["path"] as? String, let markdown = body["markdown"] as? String {
                    library.save(path, markdown: markdown)
                }
            case "open-url":
                if let s = body["url"] as? String, let url = URL(string: s), ["http", "https", "mailto"].contains(url.scheme ?? "") {
                    UIApplication.shared.open(url)
                }
            case "invoke":
                // 这个原型里编辑器还用不到原生命令（粘贴图片等之后再接）：一律答「不支持」，让那一步安静地失败
                if let id = body["id"] as? Int {
                    view?.evaluateJavaScript("window.__cnReply(\(id), false, 'not supported in this prototype')")
                }
            default:
                break
            }
        }
    }
}

/// 把一个自定义协议映射到一个文件夹：`协议://localhost/相对路径` → 文件夹里的那个文件。
/// 路径里不许有 `..`，读不到就答 404。
final class FileSchemeHandler: NSObject, WKURLSchemeHandler {
    private let base: @MainActor () -> URL?

    init(base: @escaping @MainActor () -> URL?) { self.base = base }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let root = MainActor.assumeIsolated({ base() }) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let rel = url.path.removingPercentEncoding ?? url.path
        let parts = rel.split(separator: "/").map(String.init)
        guard !parts.contains(".."), !parts.isEmpty else {
            return task.didFailWithError(URLError(.noPermissionsToReadFile))
        }
        let file = parts.reduce(root) { $0.appendingPathComponent($1) }
        guard let data = try? Data(contentsOf: file) else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            task.didReceive(response)
            task.didFinish()
            return
        }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "X-Content-Type-Options": "nosniff",
        ])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
