import SwiftUI

/// 整个界面：笔记列表 + 编辑。
/// 宽的时候（折叠屏展开、iPad）用系统的 ArrangementView 把两块并排，开合和转屏时由系统负责过渡；
/// 窄的时候（普通 iPhone、折叠屏合上）是一层一层往里走的导航。
struct RootView: View {
    @Environment(Library.self) private var library
    /// 正在看的笔记
    @State private var selection: String?
    /// 正在看的文件夹，空串是全部笔记
    @State private var folder = ""

    var body: some View {
        GeometryReader { geo in
            if geo.size.width >= 600 {
                ArrangementView {
                    NavigationStack {
                        NoteListView(selection: $selection, folder: $folder, pushes: false)
                    }
                } secondary: {
                    NavigationStack {
                        if let selection {
                            EditorScreen(path: selection)
                        } else {
                            ContentUnavailableView("没有打开的笔记", systemImage: "note.text", description: Text("从左边选一篇，或者新建一篇"))
                        }
                    }
                }
                .arrangementViewStyle(.split)
            } else {
                NavigationStack {
                    NoteListView(selection: $selection, folder: $folder, pushes: true)
                        .navigationDestination(item: $selection) { path in
                            EditorScreen(path: path)
                        }
                }
            }
        }
    }
}
