import SwiftUI

@main
enum Main {
    static func main() {
        #if os(macOS)
        if CommandLineTool.run() { return }
        #endif
        CloudNotebookApp.main()
    }
}

struct CloudNotebookApp: App {
    @State private var library = Library()
    @State private var editor = EditorHost()
    @State private var safe = Safe()
    @State private var settings = AppSettings()
    #if os(macOS)
    @State private var runner = Runner()
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var leftAt: Date?
    @State private var opened = false

    var body: some Scene {
        WindowGroup {
            RootView(opened: opened)
                .environment(library)
                .environment(editor)
                .environment(safe)
                .environment(settings)
                #if os(macOS)
                .environment(runner)
                #endif
                .tint(settings.palette.accent)
                .preferredColorScheme(settings.colorScheme)
                .task {
                    editor.library = library
                    editor.settings = settings
                    settings.changed = { editor.applySettings() }
                    library.changed = { if safe.phase == .open { Task { await safe.refresh() } } }
                    await library.open()
                    opened = true
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                // 离开超过设定的时间，加密笔记和证件夹重新上锁
                let long = leftAt.map { Date.now.timeIntervalSince($0) >= Double(settings.lockMinutes * 60) } ?? false
                leftAt = nil
                Task {
                    if long { await safe.lock(); await editor.flushAndWait(); await library.lock() }
                    // 别的设备可能改过笔记
                    await library.rescan()
                }
            case .inactive:
                // 切走之前把最后几个字存下来
                editor.flush()
            case .background:
                leftAt = leftAt ?? .now
            @unknown default: break
            }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 760)
        #endif

        #if os(macOS)
        Settings {
            TabView {
                Tab("通用", systemImage: "gearshape") { SettingsView() }
                Tab("项目文档", systemImage: "doc.on.doc") { DocsSettings() }
            }
            .environment(library).environment(safe).environment(settings)
            .tint(settings.palette.accent)
        }
        #endif
    }
}
