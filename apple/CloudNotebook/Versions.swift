import SwiftUI

/// 两份正文逐行对比
struct DiffView: View {
    enum Kind { case same, added, removed }
    struct Line: Identifiable { let id: Int; let kind: Kind; let text: String }
    private let lines: [Line]

    /// 从 `old` 变到 `new`：多出来的行标绿，没了的行标红
    init(old: String, new: String) { lines = Self.compare(old, new) }

    nonisolated static func compare(_ old: String, _ new: String) -> [Line] {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        // 特别长的笔记逐行比较太慢，直接显示新的全文
        guard a.count * b.count < 4_000_000 else { return b.enumerated().map { Line(id: $0, kind: .same, text: $1) } }
        let d = b.difference(from: a)
        var gone: [Int: String] = [:]
        var came: Set<Int> = []
        for c in d {
            switch c {
            case .remove(let o, let t, _): gone[o] = t
            case .insert(let o, _, _): came.insert(o)
            }
        }
        var out: [Line] = []
        var (i, j) = (0, 0)
        while i < a.count || j < b.count {
            if let t = gone[i] { out.append(Line(id: out.count, kind: .removed, text: t)); i += 1 }
            else if came.contains(j) { out.append(Line(id: out.count, kind: .added, text: b[j])); j += 1 }
            else { out.append(Line(id: out.count, kind: .same, text: b[j])); i += 1; j += 1 }
        }
        return out
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { l in
                    Text(l.text.isEmpty ? " " : l.text)
                        .strikethrough(l.kind == .removed)
                        .foregroundStyle(l.kind == .removed ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 2)
                        .background(l.kind == .added ? Color.green.opacity(0.18) : l.kind == .removed ? Color.red.opacity(0.14) : .clear)
                }
            }
            .font(.callout)
            .padding(.vertical, 12)
        }
    }
}

struct HistorySheet: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    let path: String
    @State private var versions: [Library.Version] = []
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            List(versions) { v in
                NavigationLink(value: v) {
                    HStack {
                        Text(v.date.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Text(Int64(v.size), format: .byteCount(style: .file)).foregroundStyle(.secondary)
                    }
                }
            }
            .overlay { if loaded && versions.isEmpty { ContentUnavailableView("还没有历史版本", systemImage: "clock.arrow.circlepath", description: Text("改动一篇笔记时会自动留下之前的内容，最多五十份")) } }
            .navigationTitle("历史版本")
            .navigationDestination(for: Library.Version.self) { v in VersionView(path: path, version: v) { dismiss() } }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 560, height: 560)
        #endif
        .task { versions = await library.history(path); loaded = true }
    }
}

struct VersionView: View {
    @Environment(Library.self) private var library
    let path: String
    let version: Library.Version
    let done: () -> Void
    @State private var text: String?

    var body: some View {
        Group {
            if let text { DiffView(old: library.text(path) ?? "", new: text) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .safeAreaInset(edge: .bottom) { Text("绿色是恢复后会回来的内容，红色是会去掉的").font(.footnote).foregroundStyle(.secondary).padding(8) }
        .navigationTitle(version.date.formatted(date: .abbreviated, time: .shortened))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("恢复") { Task { await library.restoreVersion(path, version.id); done() } }.disabled(text == nil) } }
        .task { text = await library.historyText(path, version.id) }
    }
}

/// 两台设备同时改了同一篇：让用户选
struct ConflictSheet: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    let path: String
    @State private var rivals: [Library.Rival] = []
    @State private var chosen = 0
    @State private var busy = false

    private var rival: Library.Rival? { rivals.first { $0.id == chosen } ?? rivals.first }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let r = rival {
                    if rivals.count > 1 {
                        Picker("版本", selection: $chosen) { ForEach(rivals) { Text($0.date.formatted(date: .abbreviated, time: .shortened)).tag($0.id) } }.padding(.horizontal)
                    }
                    Text("另一份来自\(r.device.isEmpty ? String(localized: "另一台设备") : r.device)，\(r.date.formatted(date: .abbreviated, time: .shortened))。绿色是那份多出来的，红色是那份没有的。")
                        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding()
                    DiffView(old: library.text(path) ?? "", new: r.text).id(r.id)
                    VStack(spacing: 10) {
                        Button { settle(.keepBoth) } label: { Text("两份都留").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                        HStack(spacing: 10) {
                            Button { settle(.keepCurrent) } label: { Text("用现在这份").frame(maxWidth: .infinity) }
                            Button { settle(.use(r)) } label: { Text("用另一份").frame(maxWidth: .infinity) }
                        }
                        .buttonStyle(.bordered)
                        Text("没选的那份会存进历史版本，不会丢。").font(.footnote).foregroundStyle(.secondary)
                    }
                    .controlSize(.large).disabled(busy).padding()
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .navigationTitle("选一个版本")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("以后再说") { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 600, height: 600)
        #endif
        .task {
            rivals = await library.rivals(path)
            chosen = rivals.first?.id ?? 0
            if rivals.isEmpty { dismiss() }
        }
    }

    private func settle(_ v: Library.Verdict) {
        busy = true
        Task { await library.settle(path, v); dismiss() }
    }
}
