import SwiftUI

/// 整个界面。Mac 是三栏；iPhone / iPad 宽的时候（折叠屏展开）列表和编辑并排，
/// 用系统的 ArrangementView，开合和转屏由系统负责过渡；窄的时候是一层一层往里走的导航。
struct RootView: View {
    @Environment(Library.self) private var library
    @Environment(EditorHost.self) private var editor
    @Environment(Safe.self) private var safe
    /// 笔记库打开好了
    let opened: Bool
    @State private var selection: String?
    /// 证件夹里正在看的条目
    @State private var safeSelection: String?
    @State private var scope: Scope = .all
    /// 宽屏上把列表收起来，整块屏幕都给正文
    @State private var listHidden = false

    var body: some View {
        layout
            // 离开一篇还没起名的笔记：按标题给文件改名
            .onChange(of: selection) { old, _ in
                guard let old else { return }
                Task {
                    // 等编辑器把最后的改动交过来、写完盘
                    try? await Task.sleep(for: .seconds(1))
                    if selection != old { await library.tidyName(old) }
                }
            }
            #if DEBUG
            .task(id: opened) { if opened { await SelfTest.run(library, editor, safe) { selection = $0 } safe: { scope = .safe; safeSelection = $0 }; if let t = library.tasks.first { scope = .tasks; selection = t.path } } }
            #endif
            .alert("出了点问题", isPresented: Binding(get: { library.problem != nil }, set: { if !$0 { library.problem = nil } })) {
                Button("好") {}
            } message: {
                Text(library.problem ?? "")
            }
    }

    @ViewBuilder
    private var layout: some View {
        #if os(macOS)
        NavigationSplitView {
            SidebarView(scope: $scope).navigationSplitViewColumnWidth(min: 170, ideal: 200)
        } content: {
            list(pushes: false).navigationSplitViewColumnWidth(min: 240, ideal: 300)
        } detail: {
            detail
        }
        #else
        GeometryReader { geo in
            if geo.size.width >= 600 {
                if #available(iOS 27.1, *) {
                    if listHidden, scope == .safe ? safeSelection != nil : selection != nil {
                        NavigationStack { detail }
                    } else if geo.size.width > geo.size.height {
                        ArrangementView {
                            NavigationStack { list(pushes: false) }
                                .splitArrangementLayoutSize(minWidth: 250, idealWidth: 330, maxWidth: 360)
                        } secondary: {
                            NavigationStack { detail }
                        }
                        .arrangementViewStyle(.split)
                    } else {
                        // 展开后竖着拿：系统的分栏在这个比例下只会上下叠（限定左右分，它就把编辑区整个藏掉），
                        // 所以自己左右排
                        HStack(spacing: 0) {
                            NavigationStack { list(pushes: false) }
                                .frame(width: 270)
                            Divider().ignoresSafeArea()
                            NavigationStack { detail }
                        }
                    }
                } else {
                    NavigationSplitView {
                        list(pushes: false)
                    } detail: {
                        detail
                    }
                }
            } else {
                NavigationStack {
                    list(pushes: true)
                        .navigationDestination(item: $selection) { NoteScreen(path: $0) }
                        .navigationDestination(item: $safeSelection) { SafeDetail(id: $0) }
                }
            }
        }
        #endif
    }

    /// 只有折叠屏那种并排布局要自己管收起列表，Mac 和 iPad 的三栏由系统管
    private var hidesList: Bool {
        #if os(iOS)
        if #available(iOS 27.1, *) { return true }
        #endif
        return false
    }

    @ViewBuilder
    private func list(pushes: Bool) -> some View {
        if scope == .safe {
            SafeListView(selection: $safeSelection, scope: $scope, pushes: pushes)
        } else if scope == .tasks {
            TaskListView(selection: $selection, scope: $scope, pushes: pushes)
        } else {
            NoteListView(selection: $selection, scope: $scope, pushes: pushes)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if scope == .safe {
            // 换一个条目就换一个界面：上一条里点开的密码不能跟着留在下一条
            SafeDetail(id: safeSelection ?? "", listHidden: hidesList ? $listHidden : nil).id(safeSelection)
        } else if let selection, library.note(selection) != nil {
            NoteScreen(path: selection, listHidden: hidesList ? $listHidden : nil)
        } else {
            ContentUnavailableView("没有打开的笔记", systemImage: "note.text", description: Text("从左边选一篇，或者新建一篇"))
        }
    }
}

/// 打开一篇：任务单有自己的界面，其它的进编辑器
struct NoteScreen: View {
    @Environment(Library.self) private var library
    let path: String
    var listHidden: Binding<Bool>?
    var body: some View {
        if library.note(path)?.task != nil { TaskScreen(path: path, listHidden: listHidden) } else { EditorScreen(path: path, listHidden: listHidden) }
    }
}

/// Mac 的侧边栏
struct SidebarView: View {
    @Environment(Library.self) private var library
    @Binding var scope: Scope

    var body: some View {
        List(selection: Binding(get: { scope }, set: { if let s = $0 { scope = s } })) {
            Label("全部笔记", systemImage: "tray.full").badge(library.notes.count).tag(Scope.all)
            Label("AI 任务", systemImage: "checklist").badge(library.tasks.count { $0.task?.myTurn == true }).tag(Scope.tasks)
            if !library.folders.isEmpty {
                Section("文件夹") {
                    ForEach(library.folders, id: \.self) { f in
                        Label(Scope.folder(f).title, systemImage: "folder")
                            .padding(.leading, CGFloat(f.filter { $0 == "/" }.count) * 14)
                            .tag(Scope.folder(f))
                    }
                }
            }
            if !library.tags.isEmpty {
                Section("标签") {
                    ForEach(library.tags, id: \.self) { Label($0, systemImage: "number").tag(Scope.tag($0)) }
                }
            }
            Section {
                Label("证件夹", systemImage: "lock.shield").tag(Scope.safe)
                Label("回收站", systemImage: "trash").tag(Scope.trash)
            }
        }
    }
}
