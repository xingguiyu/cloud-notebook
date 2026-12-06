import SwiftUI

/// 一篇笔记：正文是嵌入的编辑器，按钮是系统的工具栏项。
/// 工具栏项交给系统摆：竖着拿在顶上，折叠屏展开横拿时系统自己把它们排进侧边的竖栏里。
struct EditorScreen: View {
    @Environment(Library.self) private var library
    let path: String
    @State private var source = false
    @State private var showInfo = false

    private var note: Note? { library.notes.first { $0.path == path } }

    var body: some View {
        Group {
            if note?.locked == true {
                ContentUnavailableView("加密笔记", systemImage: "lock.fill", description: Text("这个原型还不能解锁加密笔记"))
            } else {
                EditorWebView(path: path, source: source)
                    .ignoresSafeArea(.keyboard)
            }
        }
        .navigationTitle(note?.title.isEmpty == false ? note!.title : "未命名")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                ShareLink(item: library.read(path)) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                Button { showInfo = true } label: {
                    Label("信息", systemImage: "info.circle")
                }
                .popover(isPresented: $showInfo) { info.presentationCompactAdaptation(.popover) }
                Button { source.toggle() } label: {
                    Label(source ? "预览" : "Markdown", systemImage: source ? "eye" : "chevron.left.forwardslash.chevron.right")
                }
            }
        }
    }

    private var info: some View {
        let text = Library.body(of: library.read(path))
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("字数", value: "\(text.filter { !$0.isWhitespace }.count)")
            LabeledContent("位置", value: path)
            if let note { LabeledContent("修改", value: note.modified.formatted(date: .abbreviated, time: .shortened)) }
        }
        .padding()
        .frame(minWidth: 260)
    }
}
