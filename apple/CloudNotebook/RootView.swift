import SwiftUI

/// 整个界面。Mac 是三栏；iPhone / iPad 宽的时候（折叠屏展开）列表和编辑并排，
/// 用系统的 ArrangementView，开合和转屏由系统负责过渡；窄的时候是一层一层往里走的导航。
struct RootView: View {
    @Environment(Library.self) private var library
    @Environment(EditorHost.self) private var editor
    @Environment(Safe.self) private var safe
    @Environment(AppSettings.self) private var settings
    #if os(macOS)
    @Environment(Runner.self) private var runner
    #endif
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
            #if DEBUG && os(macOS)
            .task(id: opened) { if opened { await SelfTest.engines(runner, library) { scope = .tasks; selection = $0 } } }
            #endif
            #if DEBUG
            // 看外观用：`CN_OPEN=<笔记>` 启动就打开这一篇
            .task(id: opened) { if opened, let p = ProcessInfo.processInfo.environment["CN_OPEN"] { selection = p } }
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
            list(pushes: false).navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 420)
        } detail: {
            detail.background { settings.palette.editor.ignoresSafeArea() }
        }
        // 顶上不要一整条底色：正文从玻璃按钮下面滚过去
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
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

#if os(macOS)
/// Mac 的侧边栏
struct SidebarView: View {
    @Environment(Library.self) private var library
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    @Binding var scope: Scope

    private var dark: Bool { settings.darkSidebar && scheme == .light }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                item(.all, count: library.notes.count, tinted: true)
                ForEach(Scope.smart, id: \.self) { item($0, count: $0 == .todo ? library.list(.todo).count : 0, indent: 1) }
                item(.tasks, count: library.tasks.count { $0.task?.myTurn == true }, alert: true)
                item(.safe)
                item(.trash)
                if !library.folders.isEmpty {
                    title("文件夹")
                    ForEach(library.folders, id: \.self) { f in item(.folder(f), indent: f.count { $0 == "/" }, tinted: true) }
                }
                if !library.tags.isEmpty {
                    title("标签")
                    ForEach(library.tags, id: \.self) { t in item(.tag(t), label: t.split(separator: "/").last.map(String.init), indent: t.count { $0 == "/" }) }
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 12)
        }
        .safeAreaInset(edge: .bottom) {
            Label(library.usingICloud ? "iCloud 同步中" : "只在这台设备上", systemImage: library.usingICloud ? "checkmark.icloud" : "internaldrive")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 10)
        }
        .background { ZStack { Backdrop(dark: dark); if dark { Color(red: 0.13, green: 0.14, blue: 0.16).opacity(0.5) } }.ignoresSafeArea() }
        .environment(\.colorScheme, dark ? .dark : scheme)
    }

    private func title(_ t: LocalizedStringKey) -> some View {
        Text(t).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 16).padding(.bottom, 4)
    }

    private func item(_ s: Scope, label: String? = nil, count: Int = 0, indent: Int = 0, tinted: Bool = false, alert: Bool = false) -> some View {
        Button { scope = s } label: {
            HStack(spacing: 9) {
                Image(systemName: s.icon).frame(width: 18).foregroundStyle(tinted || scope == s ? AnyShapeStyle(settings.palette.accent) : AnyShapeStyle(.secondary))
                Text(verbatim: label ?? s.title).lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    if alert {
                        Text("\(count)").font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 1).background(settings.palette.selected, in: .capsule)
                    } else { Text("\(count)").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .padding(.leading, CGFloat(indent) * 14).padding(.horizontal, 10).frame(height: 32)
            .background(scope == s ? AnyShapeStyle(.primary.opacity(0.1)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(scope == s ? .isSelected : [])
    }
}
#endif
