import SwiftUI

/// 任务单的头部信息，从笔记里读出来。规矩都在核心的 `tasks` 里
struct TaskInfo: Hashable {
    enum State: String, CaseIterable, Identifiable {
        case todo, doing, waiting, review, done, cancelled
        var id: String { rawValue }
        var label: String {
            switch self {
            case .todo: String(localized: "待开始")
            case .doing: String(localized: "进行中")
            case .waiting: String(localized: "等回复")
            case .review: String(localized: "待你验收")
            case .done: String(localized: "已完成")
            case .cancelled: String(localized: "已取消")
            }
        }
        var color: Color {
            switch self {
            case .todo, .cancelled: .secondary
            case .doing: .blue
            case .waiting: .orange
            case .review: .purple
            case .done: .green
            }
        }
    }

    var id: String
    var state: State
    var assignee: String
    var waitingOn: String

    /// 现在轮到用户
    var myTurn: Bool { state == .review || (state == .waiting && waitingOn == "me") }
    var closed: Bool { state == .done || state == .cancelled }

    init?(_ text: String) {
        let f = NoteText.front(of: text)
        guard let id = f["task"], !id.isEmpty else { return nil }
        self.id = id
        state = State(rawValue: f["state"] ?? "") ?? .todo
        assignee = f["assignee"] ?? ""
        waitingOn = f["waiting_on"] ?? ""
    }

    static func name(_ who: String) -> String {
        switch who {
        case "me": String(localized: "我")
        case "": String(localized: "谁都可以")
        case "claude": "Claude"
        case "codex": "Codex"
        case "gemini": "Gemini"
        case "deepseek": "DeepSeek"
        default: who
        }
    }
    static let known = ["claude", "codex", "gemini", "deepseek"]
}

struct TaskDetail: Decodable {
    struct Entry: Decodable, Hashable { let at: String; let by: String; let kind: String; let text: String }
    let id: String
    let path: String
    let title: String
    let state: String
    let assignee: String
    let waiting_on: String
    let brief: String
    let log: [Entry]
}

/// 所有项目的任务，轮到自己的排最前
struct TaskListView: View {
    @Environment(Library.self) private var library
    @Environment(AppSettings.self) private var settings
    @Binding var selection: String?
    @Binding var scope: Scope
    let pushes: Bool
    @State private var creating = false

    private var groups: [(title: LocalizedStringKey, notes: [Note])] {
        let all = library.tasks
        return [
            ("等我处理", all.filter { $0.task?.myTurn == true }),
            ("进行中", all.filter { $0.task.map { !$0.myTurn && ($0.state == .doing || $0.state == .waiting) } == true }),
            ("待开始", all.filter { $0.task?.state == .todo }),
            ("已结束", all.filter { $0.task?.closed == true }),
        ].filter { !$0.notes.isEmpty }
    }

    var body: some View {
        List(selection: pushes ? .constant(nil) : $selection) {
            ForEach(groups, id: \.notes) { g in
                Text(g.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 6)
                    .listRowSeparator(.hidden).listRowBackground(Color.clear).selectionDisabled()
                ForEach(g.notes) { row($0).tag($0.path) }
            }
        }
        .listStyle(.plain)
        #if os(iOS)
        .refreshable { await library.rescan() }
        #endif
        .modifier(ListBackground())
        .navigationTitle(Scope.tasks.title)
        .overlay {
            if library.tasks.isEmpty {
                ContentUnavailableView("还没有任务", systemImage: "checklist", description: Text("写清楚要做什么、交给谁。接入了的 AI 会来领，做到哪一步、有什么要问，都会写在这里。"))
            }
        }
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarLeading) { ScopeMenu(scope: $scope) }
            #endif
            ToolbarItem(placement: .primaryAction) {
                Button { creating = true } label: { Label("新建任务", systemImage: "plus") }.keyboardShortcut("n").disabled(library.root == nil)
            }
        }
        .sheet(isPresented: $creating) { NewTask { selection = $0 } }
        // 开着这一页就每几秒看一次：AI 在本机直接写文件，不一定有通知
        .task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(4)); await library.rescan() } }
    }

    @ViewBuilder
    private func row(_ note: Note) -> some View {
        if let t = note.task {
            let content = VStack(alignment: .leading, spacing: 5) {
                Text(note.title).font(.headline).lineLimit(2)
                HStack(spacing: 6) {
                    Text(verbatim: t.id)
                    Text(t.state.label).foregroundStyle(!pushes && selection == note.path ? .white : t.state.color)
                    Text(verbatim: TaskInfo.name(t.assignee))
                    Spacer()
                    Text(note.modified, format: .relative(presentation: .named))
                }
                .font(.caption).foregroundStyle(!pushes && selection == note.path ? AnyShapeStyle(.white.opacity(0.82)) : AnyShapeStyle(.secondary)).lineLimit(1)
            }
            let active = !pushes && selection == note.path
            let card = content
                .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(active ? AnyShapeStyle(settings.palette.selected) : AnyShapeStyle(.quaternary.opacity(0.4)), in: .rect(cornerRadius: 12))
                .listRowSeparator(.hidden).listRowBackground(Color.clear).listRowInsets(.init(top: 3, leading: 10, bottom: 3, trailing: 10))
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
}

/// 一个任务：要求、来龙去脉、我的回话。不用编辑器打开：AI 随时会往里追加，两边同时改会互相盖掉
struct TaskScreen: View {
    @Environment(Library.self) private var library
    let path: String
    var listHidden: Binding<Bool>?
    @State private var detail: TaskDetail?
    @State private var draft = ""
    @State private var busy = false

    private var info: TaskInfo? { library.note(path)?.task }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let detail {
                        head(detail)
                        ForEach(Array(detail.log.enumerated()), id: \.offset) { i, e in entry(e).id(i) }
                    }
                }
                .padding()
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: detail?.log.count) { _, n in if let n, n > 0 { withAnimation { proxy.scrollTo(n - 1, anchor: .bottom) } } }
        }
        .safeAreaInset(edge: .bottom) {
            if let info, !info.closed {
                VStack(spacing: 10) {
                    #if os(macOS)
                    RunBar(path: path, info: info).padding(.horizontal, 16).frame(maxWidth: 800)
                    #endif
                    answer
                }
            }
        }
        .navigationTitle(info?.id ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            if let listHidden { ToolbarItem(placement: .topBarLeading) { HideListButton(hidden: listHidden) } }
            #endif
            ToolbarItem(placement: .primaryAction) { actions }
        }
        .task(id: path) {
            detail = nil
            draft = ""
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func head(_ d: TaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: d.title).font(.title2.bold()).textSelection(.enabled)
            if let info {
                HStack(spacing: 8) {
                    Text(info.state.label).foregroundStyle(info.state.color)
                    Text("负责：\(TaskInfo.name(info.assignee))")
                    if info.state == .waiting { Text("在等：\(TaskInfo.name(info.waitingOn))") }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            TaskText(text: d.brief, folder: folder)
            Divider()
        }
    }

    private func entry(_ e: TaskDetail.Entry) -> some View {
        let mine = e.by == "me"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: TaskInfo.name(e.by)).font(.subheadline.bold())
                Text(Self.kind(e.kind)).foregroundStyle(e.kind == "question" ? .orange : e.kind == "result" ? .purple : .secondary)
                Spacer()
                Text(verbatim: String(e.at.dropLast(3))).foregroundStyle(.secondary)
            }
            .font(.caption)
            if !e.text.isEmpty { TaskText(text: e.kind == "state" ? Self.plan(e.text) : e.text, folder: folder) }
        }
        .padding(12)
        .background(mine ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 12))
    }

    private var answer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(info?.myTurn == true ? "回复后会继续做" : "留言", text: $draft, axis: .vertical).lineLimit(1...6).textFieldStyle(.plain).padding(.horizontal, 16).padding(.vertical, 11).glassEffect(.regular, in: .rect(cornerRadius: 22))
            Button { send() } label: { Image(systemName: "arrow.up").fontWeight(.semibold).frame(width: 26, height: 30) }.accessibilityLabel("发送").buttonStyle(.glassProminent).buttonBorderShape(.circle).disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16).padding(.bottom, 14)
        .frame(maxWidth: 800)
    }

    private var actions: some View {
        Menu {
            if info?.closed == true {
                Button("重新打开") { decide(.todo) }
            } else {
                Button { decide(.done) } label: { Label("验收，标为完成", systemImage: "checkmark.circle") }
                Menu("交给") {
                    ForEach(TaskInfo.known, id: \.self) { w in Button(TaskInfo.name(w)) { decide(.todo, w) } }
                    Button("谁都可以") { decide(.todo, "") }
                }
                Button("取消任务", role: .destructive) { decide(.cancelled) }
            }
        } label: { Label("处理", systemImage: "ellipsis.circle") }
        .disabled(busy || detail == nil)
    }

    private var folder: URL? { library.root?.appendingPathComponent((path as NSString).deletingLastPathComponent) }

    private static func kind(_ k: String) -> String {
        switch k {
        case "claim": String(localized: "领了任务")
        case "progress": String(localized: "进展")
        case "question": String(localized: "提问")
        case "reply": String(localized: "回复")
        case "result": String(localized: "交付")
        case "state": String(localized: "改了安排")
        default: String(localized: "留言")
        }
    }

    /// 「todo → review，codex → claude」这一行换成看得懂的说法
    private static func plan(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        lines[0] = lines[0].components(separatedBy: "，").map { part in
            part.components(separatedBy: " → ").map { TaskInfo.State(rawValue: $0)?.label ?? ($0 == "—" ? TaskInfo.name("") : TaskInfo.name($0)) }.joined(separator: " → ")
        }.joined(separator: "\n")
        return lines.joined(separator: "\n")
    }

    private func load() async {
        // 读失败（比如正好在同步）就留着上一次的，下一轮再读
        if let d: TaskDetail = try? await Core.call("task_read", ["path": path]), !Task.isCancelled {
            let grown = detail.map { $0.log != d.log } ?? false
            detail = d
            if grown { await library.rescan() }
        }
    }

    private func send() {
        let text = draft
        run("task_say", ["path": path, "text": text]) { if draft == text { draft = "" } }
    }

    private func decide(_ s: TaskInfo.State, _ who: String? = nil) {
        var args: [String: Any] = ["path": path, "state": s.rawValue]
        if let who { args["assignee"] = who }
        run("task_decide", args) {}
    }

    private func run(_ method: String, _ args: [String: Any], then: @escaping @MainActor () -> Void) {
        busy = true
        Task {
            do {
                detail = try await Core.call(method, args) as TaskDetail
                then()
                await library.rescan()
            } catch { library.problem = error.localizedDescription }
            busy = false
        }
    }
}

/// 记录里的文字：行内格式和图片。只显示任务旁边 `assets/` 里的图，不去网上取
private struct TaskText: View {
    let text: String
    let folder: URL?

    private enum Part: Hashable { case text(String), image(String) }
    private var parts: [Part] {
        var out: [Part] = []
        for line in text.components(separatedBy: "\n") {
            if let m = line.trimmingCharacters(in: .whitespaces).wholeMatch(of: /!\[[^\]]*\]\((assets\/[^)\/]+)\)/) {
                out.append(.image(String(m.1)))
            } else if case .text(let t)? = out.last {
                out[out.count - 1] = .text(t + "\n" + line)
            } else { out.append(.text(line)) }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                switch p {
                case .text(let t):
                    let s = t.trimmingCharacters(in: .newlines)
                    if !s.isEmpty {
                        Text((try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)).textSelection(.enabled)
                    }
                case .image(let rel):
                    AsyncImage(url: folder?.appendingPathComponent(rel)) { $0.resizable().scaledToFit() } placeholder: { Image(systemName: "photo").foregroundStyle(.secondary) }
                        .frame(maxWidth: 480, maxHeight: 360, alignment: .leading)
                        .clipShape(.rect(cornerRadius: 8))
                }
            }
        }
    }
}

struct NewTask: View {
    private struct Project: Decodable { let folder: String }
    private struct Info: Decodable { let projects: [Project] }

    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    let made: (String) -> Void
    @State private var title = ""
    @State private var brief = ""
    @State private var who = "claude"
    @State private var folder = ""
    @State private var linked: [String] = []
    @State private var problem = ""
    @State private var busy = false

    /// 绑定记在每台电脑上，手机上没有：那就列出已经有任务的和其余的文件夹
    private var folders: [String] {
        var out: [String] = []
        let used = library.tasks.map { ($0.folder as NSString).deletingLastPathComponent }
        let inbox = Set(library.tasks.map(\.folder))
        for f in linked + used + library.folders where !f.isEmpty && !inbox.contains(f) && !out.contains(f) { out.append(f) }
        return out
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("标题", text: $title)
                    Picker("交给", selection: $who) {
                        ForEach(TaskInfo.known, id: \.self) { Text(verbatim: TaskInfo.name($0)).tag($0) }
                        Text("谁都可以").tag("")
                    }
                    Picker("项目", selection: $folder) { ForEach(folders, id: \.self) { Text(verbatim: $0).tag($0) } }
                } footer: {
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red) } else { Text("AI 只看得到已绑定项目里的任务。在 Mac 的「设置 → 项目文档」里绑定。") }
                }
                Section("要求") { TextEditor(text: $brief).frame(minHeight: 160) }
            }
            .formStyle(.grouped)
            .navigationTitle("新建任务")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("创建") { create() }.disabled(busy || folder.isEmpty || title.trimmingCharacters(in: .whitespaces).isEmpty) }
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 480)
        #endif
        .task {
            let info: Info? = try? await Core.call("docs_info")
            linked = info?.projects.map(\.folder) ?? []
            if folder.isEmpty { folder = folders.first ?? "" }
        }
    }

    private func create() {
        busy = true
        Task {
            do {
                let path: String = try await Core.call("task_new", ["folder": folder, "title": title, "brief": brief, "assignee": who])
                await library.rescan()
                made(path)
                dismiss()
            } catch { problem = error.localizedDescription }
            busy = false
        }
    }
}
