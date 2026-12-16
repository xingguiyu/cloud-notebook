import SwiftUI

struct NoteListView: View {
    @Environment(Library.self) private var library
    @Environment(EditorHost.self) private var editor
    @Environment(AppSettings.self) private var settings
    @FocusState private var searching: Bool
    @Binding var selection: String?
    @Binding var scope: Scope
    /// 窄屏：点一篇是「进到下一层」；宽屏：点一篇是「在旁边打开」
    let pushes: Bool
    @State private var query = ""
    /// 正文里命中的笔记
    @State private var hits: Set<String> = []
    /// 要先输密码才能做的事
    @State private var locking: LockRequest?

    private var shown: [Note] {
        let all = library.list(scope)
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? all : all.filter { $0.title.localizedCaseInsensitiveContains(q) || hits.contains($0.path) }
    }

    var body: some View {
        Group {
            if scope == .trash { TrashList() } else { list }
        }
        .navigationTitle(scope.title)
        #if os(macOS)
        .toolbar(removing: scope == .trash ? nil : .title)
        #endif
        .toolbar { items }
        .sheet(item: $locking) { PasswordSheet(request: $0) }
    }

    private var list: some View {
        List(selection: pushes ? .constant(nil) : $selection) {
            ForEach(shown) { note in
                row(note)
                    .tag(note.path)
                    .listRowSeparator(.hidden)
                    .listRowInsets(.init(top: 3, leading: 10, bottom: 3, trailing: 10))
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .leading) {
                        Button { library.togglePin(note.path) } label: { Label(note.pinned ? "取消置顶" : "置顶", systemImage: note.pinned ? "pin.slash" : "pin") }
                            .tint(.orange)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { remove(note) } label: { Label("删除", systemImage: "trash") }
                        if note.task == nil {
                            Button { toggleLock(note) } label: { Label(note.locked ? "取消加密" : "加密", systemImage: note.locked ? "lock.open" : "lock") }
                                .tint(.indigo)
                        }
                    }
                    .contextMenu { menu(note) }
            }
            // 长按一篇再拖：手动排序。搜索结果按相关程度排，不能拖
            .onMove(perform: query.isEmpty ? { library.reorder(shown, from: $0, to: $1) } : nil)
        }
        .listStyle(.plain)
        .modifier(ListBackground())
        #if os(iOS)
        .refreshable { await library.rescan() }
        .searchable(text: $query, prompt: "搜索")
        #else
        .safeAreaInset(edge: .top, spacing: 0) { header }
        #endif
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            if q.isEmpty { hits = []; return }
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { hits = await library.find(q) }
        }
        .overlay {
            if library.loading && library.notes.isEmpty {
                ProgressView()
            } else if shown.isEmpty {
                ContentUnavailableView(query.isEmpty ? "这里还没有笔记" : "没有找到", systemImage: query.isEmpty ? "note.text" : "magnifyingglass")
            }
        }
    }

    #if os(macOS)
    /// 搜索、这一类的名字和篇数、排序，和旧版一样放在列表自己头上
    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索", text: $query).textFieldStyle(.plain).focused($searching).onExitCommand { query = ""; searching = false }
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 12).frame(height: 32)
            .glassEffect(.regular, in: .capsule)
            .background { Button("搜索") { searching = true }.keyboardShortcut("f", modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true) }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(scope.title).font(.headline).lineLimit(1)
                Text("\(shown.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                SortMenu().menuStyle(.borderlessButton).fixedSize().font(.caption)
            }
            .padding(.horizontal, 6)
        }
        .padding(.horizontal, 12).padding(.bottom, 8).padding(.top, 2)
    }
    #endif

    @ToolbarContentBuilder
    private var items: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) { ScopeMenu(scope: $scope) }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Button {
                if scope == .trash { scope = .all }
                selection = library.create(in: scope)
            } label: {
                Label("新建笔记", systemImage: "square.and.pencil")
            }
            .keyboardShortcut("n")
            .disabled(library.root == nil)
        }
    }

    @ViewBuilder
    private func menu(_ note: Note) -> some View {
        Button { library.togglePin(note.path) } label: { Label(note.pinned ? "取消置顶" : "置顶", systemImage: "pin") }
        Menu {
            if !note.folder.isEmpty { Button("笔记库根目录") { move(note, "") } }
            ForEach(library.folders.filter { $0 != note.folder }, id: \.self) { f in Button(f) { move(note, f) } }
        } label: { Label("移动到", systemImage: "folder") }
        if note.task == nil { Button { toggleLock(note) } label: { Label(note.locked ? "取消加密" : "加密", systemImage: note.locked ? "lock.open" : "lock") } }
        if !note.locked && note.task == nil {
            Menu {
                ForEach(DocStatus.allCases) { s in
                    Button { mark(note, s) } label: { if note.status == s { Label(s.label, systemImage: "checkmark") } else { Text(s.label) } }
                }
                if note.status != nil { Button("清除状态") { mark(note, nil) } }
            } label: { Label("文档状态", systemImage: "doc.badge.gearshape") }
        }
        Divider()
        Button(role: .destructive) { remove(note) } label: { Label("移到回收站", systemImage: "trash") }
    }

    private func remove(_ note: Note) {
        if selection == note.path { selection = nil }
        Task { await library.trash(note.path) }
    }

    private func move(_ note: Note, _ folder: String) {
        Task {
            let to = await library.move(note.path, to: folder)
            if selection == note.path { selection = to }
        }
    }

    private func mark(_ note: Note, _ status: DocStatus?) {
        Task {
            // 正在编辑的先交稿，免得改状态时用的是旧内容
            await editor.flushAndWait()
            await library.mark(note.path, status)
        }
    }

    private func toggleLock(_ note: Note) {
        let act: @MainActor () async -> Void = {
            if note.locked { await library.decrypt(note.path) } else { await library.encrypt(note.path) }
        }
        if library.unlocked { Task { await act() } } else { locking = LockRequest(then: act) }
    }

    @ViewBuilder
    private func row(_ note: Note) -> some View {
        let card = NoteCard(note: note, active: !pushes && selection == note.path, folder: library.root?.appendingPathComponent(note.folder), fill: settings.palette.selected)
        if pushes {
            Button { selection = note.path } label: { card.contentShape(Rectangle()) }.buttonStyle(.plain)
        } else {
            #if os(macOS)
            card.background { PlainSelection() }
            #else
            card
            #endif
        }
    }
}

/// 列表里的一张卡片。选中的用主题色
struct NoteCard: View {
    let note: Note
    let active: Bool
    let folder: URL?
    let fill: Color

    private var dim: AnyShapeStyle { active ? AnyShapeStyle(.white.opacity(0.82)) : AnyShapeStyle(.secondary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                if note.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.tint)) }
                if note.conflicted { Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.yellow).accessibilityLabel("有两个版本") }
                if note.locked { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(dim) }
                Text(note.title).font(.headline).lineLimit(1)
            }
            if !note.excerpt.isEmpty { Text(note.excerpt).font(.subheadline).lineSpacing(3).foregroundStyle(dim).lineLimit(3) }
            if let folder, !note.images.isEmpty {
                HStack(spacing: 6) { ForEach(note.images.prefix(2), id: \.self) { NoteThumb(url: folder.appendingPathComponent($0)) } }
            }
            // 一行放不下就少放几个标签，不把标签挤成省略号
            ViewThatFits(in: .horizontal) { meta(tags: 2); meta(tags: 1); meta(tags: 0) }
                .font(.caption).foregroundStyle(dim).lineLimit(1)
        }
        .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(active ? AnyShapeStyle(fill) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 12))
        .overlay(alignment: .bottom) { if !active { Divider().padding(.horizontal, 12).offset(y: 3) } }
    }

    private func meta(tags: Int) -> some View {
        HStack(spacing: 6) {
            if note.missing {
                Label("正在从 iCloud 下载", systemImage: "icloud.and.arrow.down")
            } else {
                Text(note.modified, format: Calendar.current.isDateInToday(note.modified) ? .dateTime.hour().minute() : .dateTime.year().month().day())
                if note.words > 0 { Text("\(note.words) 字") }
                if let t = note.task { chip(t.id); chip(t.state.label, t.state.color) }
                if let s = note.status { chip(s.label, s.color) }
                ForEach(note.tags.prefix(tags), id: \.self) { chip("#" + $0) }
            }
        }
    }

    private func chip(_ text: String, _ color: Color? = nil) -> some View {
        Text(verbatim: text)
            .foregroundStyle(active ? AnyShapeStyle(.white) : color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(active ? AnyShapeStyle(.white.opacity(0.2)) : AnyShapeStyle(.quaternary.opacity(0.6)), in: .capsule)
    }
}

/// 回收站：放回去，或者彻底删掉
struct TrashList: View {
    @Environment(Library.self) private var library
    @State private var items: [TrashItem] = []
    @State private var loaded = false
    @State private var deleting: TrashItem?

    var body: some View {
        List(items) { item in
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.headline).lineLimit(1)
                    Text("删除于 \(item.deleted.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("恢复") { Task { await library.restore(item); await load() } }
                    .buttonStyle(.bordered)
            }
            .swipeActions { Button(role: .destructive) { deleting = item } label: { Label("彻底删除", systemImage: "trash.slash") } }
            .contextMenu { Button("彻底删除", role: .destructive) { deleting = item } }
        }
        .overlay { if loaded && items.isEmpty { ContentUnavailableView("回收站是空的", systemImage: "trash") } }
        .task { await load() }
        .confirmationDialog("彻底删除「\(deleting?.name ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { item in
            Button("彻底删除", role: .destructive) { Task { await library.deleteForever(item); await load() } }
        } message: { _ in Text("删除后不能恢复。") }
    }

    private func load() async {
        items = await library.trashed()
        loaded = true
    }
}

/// iPhone 上代替侧边栏的分类菜单，笔记列表和证件夹共用
struct ScopeMenu: View {
    @Environment(Library.self) private var library
    @Binding var scope: Scope
    @State private var showSettings = false

    var body: some View {
        Menu {
            Picker("分类", selection: $scope) {
                Label("全部笔记", systemImage: "tray.full").tag(Scope.all)
                Label("AI 任务", systemImage: "checklist").tag(Scope.tasks)
                ForEach(Scope.smart, id: \.self) { Label($0.title, systemImage: $0.icon).tag($0) }
                ForEach(library.folders, id: \.self) { Label($0, systemImage: "folder").tag(Scope.folder($0)) }
            }
            if !library.tags.isEmpty {
                Menu {
                    Picker("标签", selection: $scope) { ForEach(library.tags, id: \.self) { Text($0).tag(Scope.tag($0)) } }
                } label: { Label("标签", systemImage: "number") }
            }
            if scope != .safe { SortMenu() }
            Divider()
            Button { scope = .safe } label: { Label("证件夹", systemImage: "lock.shield") }
            Button { scope = .trash } label: { Label("回收站", systemImage: "trash") }
            Button { showSettings = true } label: { Label("设置", systemImage: "gearshape") }
        } label: { Label("分类", systemImage: "line.3.horizontal") }
        .sheet(isPresented: $showSettings) { NavigationStack { SettingsView() } }
    }
}

struct SortMenu: View {
    @Environment(Library.self) private var library
    var body: some View {
        @Bindable var library = library
        Menu {
            Picker("排序", selection: $library.sort) { ForEach(Sort.allCases) { Text($0.label).tag($0) } }
                .pickerStyle(.inline)
        } label: { Label("排序", systemImage: "arrow.up.arrow.down") }
    }
}
