import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum ExportFormat: String, CaseIterable, Identifiable {
    case pdf, html, markdown, zip
    var id: String { rawValue }
    var label: LocalizedStringKey {
        switch self {
        case .pdf: "PDF"
        case .html: "网页（HTML）"
        case .markdown: "Markdown"
        case .zip: "Markdown 和图片（压缩包）"
        }
    }
    var icon: String {
        switch self {
        case .pdf: "doc.richtext"
        case .html: "globe"
        case .markdown: "doc.plaintext"
        case .zip: "doc.zipper"
        }
    }
}

/// 把一篇笔记做成可以发出去的文件。文件放在临时目录里，发完就删：加密笔记导出的是明文
@MainActor
enum Exporter {
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("export")

    static func clean() { try? FileManager.default.removeItem(at: folder) }

    static func make(_ format: ExportFormat, path: String, text: String, library: Library, editor: EditorHost, template: String) async throws -> URL {
        clean()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let title = NoteText.title(of: text) ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let name = String(title.replacing(/[\/\\:*?"<>|\n]/, with: "-").trimmingCharacters(in: .whitespaces).prefix(80))
        let file = folder.appendingPathComponent(name.isEmpty ? "note" : name)
        switch format {
        case .markdown:
            let url = file.appendingPathExtension("md")
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        case .html:
            let url = file.appendingPathExtension("html")
            try await editor.html(path, text, title: title, template: template, inline: true).write(to: url, atomically: true, encoding: .utf8)
            return url
        case .pdf:
            let url = file.appendingPathExtension("pdf")
            try await PDFMaker(library: library).write(editor.html(path, text, title: title, template: template, inline: false), to: url)
            return url
        case .zip:
            let (markdown, images) = try await editor.bundle(path, text)
            try FileManager.default.createDirectory(at: file.appendingPathComponent("assets"), withIntermediateDirectories: true)
            try markdown.write(to: file.appendingPathComponent(file.lastPathComponent + ".md"), atomically: true, encoding: .utf8)
            for i in images {
                guard let root = library.root, !i.src.split(separator: "/").contains("..") else { continue }
                try? FileManager.default.copyItem(at: root.appendingPathComponent(i.src), to: file.appendingPathComponent("assets/\(i.name)"))
            }
            // 系统在「准备上传一个文件夹」时会把它打成 zip
            var failure: NSError?
            var moved: Error?
            let url = file.appendingPathExtension("zip")
            NSFileCoordinator().coordinate(readingItemAt: file, options: .forUploading, error: &failure) { zip in
                do { try FileManager.default.copyItem(at: zip, to: url) } catch { moved = error }
            }
            if let e = failure ?? moved { throw e }
            return url
        }
    }
}

/// 用一个不显示的网页把排好版的 HTML 分页画成 PDF：文字能选中、能搜索
@MainActor
final class PDFMaker: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private var loaded: CheckedContinuation<Void, Error>?
    #if os(macOS)
    private let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 595, height: 842), styleMask: [], backing: .buffered, defer: false)
    #endif

    init(library: Library) {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(FileSchemeHandler(imagesOnly: true) { library.root }, forURLScheme: "vault")
        // A4 去掉页边距之后的宽度
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 483, height: 730), configuration: config)
        super.init()
        view.navigationDelegate = self
        #if os(macOS)
        window.isReleasedWhenClosed = false
        window.contentView = view
        #endif
    }

    func write(_ html: String, to url: URL) async throws {
        try await withCheckedThrowingContinuation { c in
            loaded = c
            view.loadHTMLString(html, baseURL: nil)
        }
        // 「加载完成」不等于图片能画出来：大图是异步解码的，等都解码好再画
        _ = try? await view.callAsyncJavaScript("await Promise.all([...document.images].map(i => i.decode().catch(() => {})))", contentWorld: .page)
        let paper = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        #if os(iOS)
        let r = Pages(paper: paper, margin: 56)
        r.addPrintFormatter(view.viewPrintFormatter(), startingAtPageAt: 0)
        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, paper, nil)
        r.prepare(forDrawingPages: NSRange(location: 0, length: r.numberOfPages))
        for i in 0..<r.numberOfPages { UIGraphicsBeginPDFPage(); r.drawPage(at: i, in: paper) }
        UIGraphicsEndPDFContext()
        guard r.numberOfPages > 0, data.length > 0 else { throw CoreError("PDF 没有生成出来") }
        try data.write(to: url, options: .atomic)
        #else
        let info = NSPrintInfo()
        info.paperSize = paper.size
        (info.topMargin, info.bottomMargin, info.leftMargin, info.rightMargin) = (56, 56, 56, 56)
        (info.isVerticallyCentered, info.isHorizontallyCentered) = (false, false)
        (info.horizontalPagination, info.verticalPagination) = (.fit, .automatic)
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let op = view.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = NSRect(origin: .zero, size: paper.size)
        // 在 WKWebView 上同步打印会无限分页，必须挂在窗口上异步跑；放一个不显示的窗口。
        // 它不保证会通知「打印完了」，所以看文件：出现了，而且一秒内大小不再变
        op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        var (last, still) = (0, 0)
        for _ in 0..<600 {
            try await Task.sleep(for: .milliseconds(200))
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            still = size > 0 && size == last ? still + 1 : 0
            last = size
            if still >= 5 { return }
        }
        throw CoreError("PDF 没有生成出来")
        #endif
    }

    #if os(iOS)
    private final class Pages: UIPrintPageRenderer {
        private let paper: CGRect
        private let margin: CGFloat
        init(paper: CGRect, margin: CGFloat) { (self.paper, self.margin) = (paper, margin); super.init() }
        override var paperRect: CGRect { paper }
        override var printableRect: CGRect { paper.insetBy(dx: margin, dy: margin) }
    }
    #endif

    /// 只显示递进来的这一页。别的地址一律不去，否则系统会弹窗找能打开它的应用
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loaded?.resume(throwing: error); loaded = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loaded?.resume(throwing: error); loaded = nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loaded?.resume(throwing: CoreError("PDF 没有生成出来")); loaded = nil }
}

/// 分享按钮：选一种格式，做好文件后交给系统的分享面板（Mac 上是存到哪里）
struct ExportMenu: View {
    @Environment(Library.self) private var library
    @Environment(EditorHost.self) private var editor
    @Environment(AppSettings.self) private var settings
    let path: String
    @State private var busy = false
    @State private var ready: Ready?

    struct Ready: Identifiable { let url: URL; var id: URL { url } }

    var body: some View {
        @Bindable var settings = settings
        Menu {
            ForEach(ExportFormat.allCases) { f in Button { make(f) } label: { Label(f.label, systemImage: f.icon) } }
            Divider()
            Picker("排版", selection: $settings.exportTemplate) {
                Text("简洁").tag("clean")
                Text("书籍").tag("book")
                Text("学术").tag("academic")
                Text("现代").tag("modern")
            }
            .pickerStyle(.menu)
        } label: {
            if busy { ProgressView() } else { Label("分享", systemImage: "square.and.arrow.up") }
        }
        .disabled(busy)
        #if os(iOS)
        .sheet(item: $ready, onDismiss: Exporter.clean) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
        #endif
    }

    private func make(_ format: ExportFormat) {
        busy = true
        Task {
            defer { busy = false }
            // 先让编辑器把刚打的字交出来，导出的才是最新内容
            await editor.flushAndWait()
            guard let text = library.text(path) else { return }
            do {
                let url = try await Exporter.make(format, path: path, text: text, library: library, editor: editor, template: settings.exportTemplate)
                #if os(iOS)
                ready = Ready(url: url)
                #else
                let panel = NSSavePanel()
                panel.nameFieldStringValue = url.lastPathComponent
                if panel.runModal() == .OK, let to = panel.url {
                    try? FileManager.default.removeItem(at: to)
                    try FileManager.default.copyItem(at: url, to: to)
                }
                Exporter.clean()
                #endif
            } catch { library.problem = error.localizedDescription }
        }
    }
}

#if os(iOS)
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}
#endif
