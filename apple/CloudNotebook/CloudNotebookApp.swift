import SwiftUI

@main
struct CloudNotebookApp: App {
    @State private var library = Library()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .task { await library.open() }
                // 回到前台：别的设备可能改过笔记，重新看一遍
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await library.rescan() } }
                }
        }
    }
}
