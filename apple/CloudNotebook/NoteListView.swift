import SwiftUI

struct NoteListView: View {
    @Environment(Library.self) private var library
    @Binding var selection: String?
    @Binding var folder: String
    /// 窄屏：点一篇是「进到下一层」；宽屏：点一篇是「在右边打开」
    let pushes: Bool
    @State private var query = ""

    private var shown: [Note] {
        library.notes.filter { note in
            (folder.isEmpty || note.folder == folder || note.folder.hasPrefix(folder + "/"))
                && (query.isEmpty || note.title.localizedCaseInsensitiveContains(query) || note.excerpt.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        List(selection: pushes ? nil : $selection) {
            ForEach(shown) { note in
                row(note)
                    .tag(note.path)
            }
        }
        .listStyle(.plain)
        .overlay {
            if library.loading {
                ProgressView()
            } else if shown.isEmpty {
                ContentUnavailableView(query.isEmpty ? "这里还没有笔记" : "没有找到", systemImage: query.isEmpty ? "note.text" : "magnifyingglass")
            }
        }
        .navigationTitle(folder.isEmpty ? "全部笔记" : (folder as NSString).lastPathComponent)
        .searchable(text: $query, prompt: "搜索")
        .refreshable { await library.rescan() }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("文件夹", selection: $folder) {
                        Label("全部笔记", systemImage: "tray.full").tag("")
                        ForEach(library.folders, id: \.self) { f in
                            Label(f, systemImage: "folder").tag(f)
                        }
                    }
                } label: {
                    Label("文件夹", systemImage: "line.3.horizontal")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if let path = library.create(in: folder) { selection = path }
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ note: Note) -> some View {
        let content = VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                if note.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange) }
                if note.locked { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                Text(note.title.isEmpty ? "未命名" : note.title)
                    .font(.headline)
                    .lineLimit(1)
            }
            if !note.excerpt.isEmpty {
                Text(note.excerpt)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Text(note.modified, format: .relative(presentation: .named))
                ForEach(note.tags.prefix(3), id: \.self) { tag in
                    Text("#" + tag)
                }
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)

        if pushes {
            Button { selection = note.path } label: { content.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                .buttonStyle(.plain)
        } else {
            content
        }
    }
}
