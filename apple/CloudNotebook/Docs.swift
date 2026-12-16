import SwiftUI

/// 项目文档的状态，写在文件头部的 `status`，和桌面版、MCP 服务同一套
enum DocStatus: String, CaseIterable, Identifiable {
    case current, draft, superseded, archived
    var id: String { rawValue }
    var label: String {
        switch self {
        case .current: String(localized: "当前有效")
        case .draft: String(localized: "草稿")
        case .superseded: String(localized: "已被取代")
        case .archived: String(localized: "已归档")
        }
    }
    var color: Color {
        switch self {
        case .current: .green
        case .draft: .orange
        case .superseded, .archived: .secondary
        }
    }
}

#if os(macOS)
import AppKit

/// `<可执行文件> mcp`：给 Claude Code、Cursor 这类工具用的服务，不开界面
enum CommandLineTool {
    /// 处理完了返回 true
    static func run() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let first = args.first, ["mcp", "tool"].contains(first) else { return false }
        var test = false
        #if DEBUG
        test = ProcessInfo.processInfo.environment["CN_ROOT"] != nil
        #endif
        let json = (try? JSONEncoder().encode(args)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return cn_cli(json, Library.dataFolder(test: test).path, version) == 1
    }
}

/// 设置里的「项目文档」
struct DocsSettings: View {
    private struct Project: Decodable, Identifiable {
        let folder: String
        let dirs: [String]
        let remotes: [String]
        var id: String { folder }
    }
    private struct Info: Decodable { let write: Bool; let broken: Bool; let projects: [Project] }

    @Environment(Library.self) private var library
    @State private var info: Info?
    @State private var problem = ""
    @State private var copied = ""

    private var exe: String { Bundle.main.executablePath ?? "" }
    private var command: String { "claude mcp add --scope user cloud-notebook -- \"\(exe)\" mcp" }
    private var config: String {
        let o: [String: Any] = ["mcpServers": ["cloud-notebook": ["command": exe, "args": ["mcp"]]]]
        return (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    var body: some View {
        Form {
            Section {
                Text("用 Claude Code、Cursor 这类工具写代码时，计划、方案、设计文档会散落在各个仓库里。接入后，AI 可以把它们存进笔记库里对应项目的文件夹，并标明哪一份是当前有效的、哪一份已经被取代。仓库里的原文件不会被移动或删除。")
                Text("AI 只能读写已绑定项目的文档文件夹，读不到其他笔记，也碰不到证件夹里的密钥和证件。")
            } header: { Text("让 AI 编程工具把文档存进来") }
            .font(.callout).foregroundStyle(.secondary)
            Section {
                code(command, id: "command")
            } header: { Text(verbatim: "Claude Code") } footer: { Text("在终端里运行一次。") }
            Section {
                code(config, id: "config")
            } header: { Text("Cursor 等其他工具") } footer: { Text("把这段加进它的 MCP 配置文件。") }
            Section {
                Toggle("允许 AI 写入（保存文档、改状态、导入）", isOn: Binding(get: { info?.write ?? true }, set: { allow in act("docs_set_write", ["allow": allow]) }))
                    .disabled(info == nil || info?.broken == true)
            } footer: { Text(info?.broken == true ? "项目配置文件（projects.json）损坏，现在只能读取。" : "关掉后 AI 只能读取项目文档。") }
            Section {
                ForEach(info?.projects ?? []) { p in
                    LabeledContent {
                        Button("解除") { act("docs_unbind", ["folder": p.folder]) }
                    } label: {
                        Text(verbatim: p.folder)
                        ForEach(p.dirs + p.remotes, id: \.self) { Text(verbatim: $0).textSelection(.enabled) }
                    }
                }
                Menu("把文件夹绑定到本地项目…") { ForEach(library.folders, id: \.self) { f in Button(f) { pick(f) } } }
                    .disabled(library.folders.isEmpty || info == nil)
            } header: { Text("已绑定的项目") } footer: {
                VStack(alignment: .leading) {
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
                    Text("AI 第一次在某个仓库里保存文档时，会自动在「项目文档」下新建同名文件夹并绑定。")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 620)
        .task(id: library.root) { if library.root != nil { await load() } }
    }

    private func code(_ text: String, id: String) -> some View {
        HStack(alignment: .top) {
            Text(verbatim: text).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button(copied == id ? "已复制" : "复制") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = id
            }
        }
    }

    private func load() async {
        do { info = try await Core.call("docs_info") } catch { problem = error.localizedDescription }
    }

    private func act(_ method: String, _ args: [String: Any]) {
        Task {
            problem = ""
            do { try await Core.run(method, args) } catch { problem = error.localizedDescription }
            await load()
        }
    }

    private func pick(_ folder: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(localized: "选这个项目在电脑上的目录")
        panel.prompt = String(localized: "绑定")
        if panel.runModal() == .OK, let url = panel.url { act("docs_bind", ["folder": folder, "dir": url.path]) }
    }
}
#endif
