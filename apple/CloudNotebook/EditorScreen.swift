import PhotosUI
import SwiftUI

/// 一篇笔记：正文是嵌入的编辑器，按钮是系统的工具栏项。
/// 工具栏项交给系统摆：竖着拿在顶上，折叠屏展开横拿时系统自己把它们排进侧边的竖栏里。
struct EditorScreen: View {
    @Environment(Library.self) private var library
    @Environment(EditorHost.self) private var editor
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    let path: String
    /// 收起 / 展开旁边的列表；没有并排列表时是 nil
    var listHidden: Binding<Bool>?
    @State private var source = false
    @State private var showInfo = false
    @State private var showHistory = false
    @State private var settling = false
    @State private var picked: PhotosPickerItem?

    private var note: Note? { library.note(path) }
    private var text: String? { library.text(path) }

    var body: some View {
        @Bindable var editor = editor
        content
            .navigationTitle(note?.title ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleDisplayMode(.inline)
            #endif
            .toolbar { if let text { items(text) } }
            .photosPicker(isPresented: $editor.pickingImage, selection: $picked, matching: .images)
            .onChange(of: picked) { _, item in
                picked = nil
                if let item { insert(item) }
            }
            .alert("插入链接", isPresented: $editor.askingLink) {
                TextField("https://", text: $editor.linkDraft)
                Button("取消", role: .cancel) {}
                Button("插入") { editor.insertLink() }
            }
            // 解锁后就把这篇的明文准备好
            .task(id: "\(path) \(library.unlocked) \(note?.locked == true)") {
                if library.unlocked, note?.locked == true {
                    do { try await library.reveal(path) } catch { library.problem = error.localizedDescription }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let text {
            EditorWebView(path: path, text: text, source: source)
                .ignoresSafeArea(.container)
                #if os(macOS)
                .overlay(alignment: .bottom) {
                    if settings.formatBar {
                        HStack(spacing: 2) { FormatButtons(editor: editor) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).menuStyle(.borderlessButton).menuIndicator(.hidden).controlSize(.large).tint(.primary).foregroundStyle(.primary)
                            .padding(.horizontal, 14).frame(height: 44)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .padding(.bottom, 18)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                #endif
                .overlay(alignment: .bottom) {
                    if note?.conflicted == true {
                        Button { settling = true } label: { Label("这篇在两台设备上都改过，点这里选", systemImage: "exclamationmark.triangle.fill") }
                            .buttonStyle(.glassProminent).tint(.orange).padding(.bottom, 12)
                    }
                }
                .sheet(isPresented: $settling) { ConflictSheet(path: path) }
                .sheet(isPresented: $showHistory) { HistorySheet(path: path) }
                // 切换应用时系统会给界面拍快照：别把加密笔记的内容拍进去
                .overlay { if note?.locked == true && scenePhase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
        } else if note?.missing == true {
            ContentUnavailableView("正在从 iCloud 下载", systemImage: "icloud.and.arrow.down", description: Text("下载好之后会自动显示"))
        } else if library.unlocked {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            PasswordForm {}
        }
    }

    @ToolbarContentBuilder
    private func items(_ text: String) -> some ToolbarContent {
        #if os(iOS)
        if let listHidden {
            ToolbarItem(placement: .topBarLeading) { HideListButton(hidden: listHidden) }
        }
        #endif
        ToolbarItemGroup(placement: .primaryAction) {
            ExportMenu(path: path)
            Button { showInfo = true } label: { Label("信息", systemImage: "info.circle") }
                .popover(isPresented: $showInfo) { info(text).presentationCompactAdaptation(.popover) }
            Button { source.toggle() } label: {
                Label(source ? "预览" : "Markdown", systemImage: source ? "eye" : "chevron.left.forwardslash.chevron.right")
            }
        }
        #if os(macOS)
        // 平时只留两个常用的，其余的收在底下那条格式栏里
        ToolbarItemGroup(placement: .secondaryAction) {
            HeadingMenu(editor: editor)
            Button { editor.exec("todo") } label: { Label("待办", systemImage: "checklist") }
            Button { withAnimation(.snappy) { settings.formatBar.toggle() } } label: { Label(settings.formatBar ? "收起格式栏" : "更多格式", systemImage: settings.formatBar ? "chevron.down.circle" : "ellipsis.circle") }
        }
        #endif
    }

    private func info(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("字数", value: "\(NoteText.body(of: text).filter { !$0.isWhitespace }.count)")
            LabeledContent("位置", value: path)
            if let note { LabeledContent("修改时间", value: note.modified.formatted(date: .abbreviated, time: .shortened)) }
            if note?.locked == false { Button("历史版本…") { showInfo = false; showHistory = true } }
        }
        .padding()
        .frame(minWidth: 260)
    }

    private func insert(_ item: PhotosPickerItem) {
        let path = path
        Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw CoreError("读不到这张图片") }
                try await editor.insertImage(data, into: path)
            } catch { library.problem = error.localizedDescription }
        }
    }
}

/// 收起旁边的列表，或者再展开
struct HideListButton: View {
    @Binding var hidden: Bool
    var body: some View {
        Button { withAnimation { hidden.toggle() } } label: {
            Label(hidden ? "显示列表" : "收起列表", systemImage: hidden ? "sidebar.left" : "arrow.up.left.and.arrow.down.right")
        }
    }
}

struct HeadingMenu: View {
    let editor: EditorHost
    var body: some View {
        Menu {
            ForEach(1..<5) { n in Button("标题 \(n)") { editor.exec("h\(n)") } }
            Button("正文") { editor.exec("paragraph") }
        } label: { Label("标题", systemImage: "textformat") }
    }
}

/// 全部格式按钮：iPhone 上浮在键盘上面，Mac 上是编辑区底下可以收起的一条
struct FormatButtons: View {
    let editor: EditorHost

    var body: some View {
        HeadingMenu(editor: editor)
        button("待办", "checklist", "todo")
        button("列表", "list.bullet", "bullet")
        button("编号列表", "list.number", "ordered")
        button("粗体", "bold", "bold")
        button("斜体", "italic", "italic")
        button("删除线", "strikethrough", "strike")
        button("行内代码", "chevron.left.forwardslash.chevron.right", "code")
        Button { editor.linkDraft = ""; editor.askingLink = true } label: { Label("链接", systemImage: "link") }
        Button { editor.pickingImage = true } label: { Label("图片", systemImage: "photo") }
        button("引用", "text.quote", "quote")
        button("代码块", "curlybraces", "codeblock")
        button("表格", "tablecells", "table")
        button("分隔线", "minus", "hr")
    }

    private func button(_ title: LocalizedStringKey, _ icon: String, _ command: String) -> some View {
        Button { editor.exec(command) } label: { Label(title, systemImage: icon).frame(minWidth: 26, minHeight: 30) }
            #if os(macOS)
            .help(title)
            #endif
    }
}

#if os(iOS)
/// 键盘上面那条格式工具栏
struct KeyboardBar: View {
    let editor: EditorHost

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    FormatButtons(editor: editor)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .frame(width: 42, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 8)
            }
            .scrollIndicators(.hidden)
            .clipShape(Capsule())
            .glassEffect(.regular, in: .capsule)
            Button { editor.hideKeyboard() } label: {
                Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44).contentShape(Circle())
            }
            .accessibilityLabel("收起键盘")
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }
}
#endif
