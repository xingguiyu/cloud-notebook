#if os(macOS)
import AppKit
import SwiftUI

/// 从任务里直接启动 Claude Code / Codex。
///
/// 每次都由用户点「开始」；点过之后，用户回了话它会自己接着做（应用开着的时候），次数有上限。
/// 启动的是用户自己装的命令行工具，用的是用户自己的额度。给的权限由这里定，不用「跳过所有确认」那类开关。
@MainActor
@Observable
final class Runner {
    enum Engine: String { case claude, codex }

    /// 这次允许它做到哪一步
    enum Access: String, CaseIterable, Identifiable {
        case look, edit, run
        var id: String { rawValue }
        var label: LocalizedStringKey {
            switch self {
            case .look: "只看，不改文件"
            case .edit: "可以改这个项目的文件"
            case .run: "可以改文件和运行命令"
            }
        }
    }

    struct Line: Identifiable { let id: Int; let text: String; let bad: Bool }

    @Observable
    final class Run: Identifiable {
        let id = UUID()
        let task: String
        let engine: Engine
        let access: Access
        let folder: String
        let began = Date.now
        var ended: Date?
        var lines: [Line] = []
        /// 没正常结束的原因
        var problem: String?
        @ObservationIgnored fileprivate var process: Process?
        @ObservationIgnored fileprivate var errors = ""
        @ObservationIgnored fileprivate var log: FileHandle?
        @ObservationIgnored fileprivate var stopping = false
        var live: Bool { ended == nil }

        init(task: String, engine: Engine, access: Access, folder: String) {
            (self.task, self.engine, self.access, self.folder) = (task, engine, access, folder)
        }
    }

    static let minutes = 30
    static let turns = 60
    private static let continues = 10

    /// 每个任务最近的一次，键是任务笔记的路径
    private(set) var runs: [String: Run] = [:]
    /// 点过「开始」的任务：用户回话后自动接着做。`seen` 是上次看到的记录条数
    private struct Armed { let engine: Engine; let access: Access; var left: Int; var seen: Int }
    private var armed: [String: Armed] = [:]
    private var watching: Task<Void, Never>?
    private var awake: NSObjectProtocol?

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.runs.values.filter(\.live).forEach { Self.kill($0, hard: true) } }
        }
    }

    /// 这个任务现在该谁动。不是能启动的工具就返回 nil
    static func next(_ t: TaskInfo) -> Engine? {
        switch t.state {
        case .todo, .doing: Engine(rawValue: t.assignee)
        case .waiting: Engine(rawValue: t.waitingOn)
        default: nil
        }
    }

    // MARK: 开始和停止

    /// 用户点了「开始」
    func start(_ path: String, _ engine: Engine, _ access: Access) async throws {
        let detail: TaskDetail = try await Core.call("task_read", ["path": path])
        let info = try await Core.call("docs_info") as Info
        guard let project = info.projects.filter({ path.hasPrefix($0.folder + "/") }).max(by: { $0.folder.count < $1.folder.count }),
              let dir = project.dirs.first(where: { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }) else {
            throw CoreError(String(localized: "这个任务所在的文件夹还没绑定到本地项目。到「设置 → 项目文档」里绑定后再开始。"))
        }
        guard info.write else { throw CoreError(String(localized: "「允许 AI 写入」关着，AI 没法往任务里写。到「设置 → 项目文档」里打开。")) }
        let answering = detail.waiting_on == engine.rawValue
        try await launch(path, detail.id, engine, access, dir, answering ? Self.answerPrompt(detail.id) : Self.workPrompt(detail.id))
        // 只是来回答一个问题的，答完就走，不跟着这个任务
        if !answering { armed[path] = Armed(engine: engine, access: access, left: Self.continues, seen: detail.log.count); watch() }
    }

    func stop(_ path: String) {
        armed[path] = nil
        guard let run = runs[path], run.live else { return }
        run.stopping = true
        Self.kill(run, hard: false)
    }

    private struct Info: Decodable {
        struct Project: Decodable { let folder: String; let dirs: [String] }
        let write: Bool
        let projects: [Project]
    }

    private static func workPrompt(_ id: String) -> String {
        """
        The user started you from Cloud Notebook to work on shared task \(id) of this project. Use the cloud-notebook tools. \
        Read the task first, including everything said so far. Claim it if it is still in state todo, then do the work. \
        Report progress at milestones. If you need a decision, call ask_question and then end your turn: you will be started again when it is answered. \
        When the work is finished, call submit_result. Work only on this task. \
        Nobody can approve permission prompts during this run. If something is not permitted, do not look for a way around it: say in the task what is blocked and what you need.
        """
    }
    private static func answerPrompt(_ id: String) -> String {
        "The user started you from Cloud Notebook because shared task \(id) of this project is waiting for your answer. Read the task with the cloud-notebook tools, look at the project if you need to, answer with the reply tool, then end your turn. Do not do the task itself."
    }

    private func launch(_ path: String, _ id: String, _ engine: Engine, _ access: Access, _ dir: String, _ prompt: String) async throws {
        if runs[path]?.live == true { throw CoreError(String(localized: "这个任务已经在跑了")) }
        // 两个会改文件的同时在一个目录里，会互相踩
        if access != .look, let other = runs.values.first(where: { $0.live && $0.folder == dir && $0.access != .look }) {
            throw CoreError(String(localized: "\(TaskInfo.name(other.engine.rawValue)) 正在改这个项目的文件，等它停下来再开始，或者选「只看」。"))
        }
        // 先占住位置：下面要等，期间又点一次不能启动两个
        let run = Run(task: id, engine: engine, access: access, folder: dir)
        runs[path] = run
        do {
            let found = await Self.locate(engine)
            guard let exe = found.exe else { throw CoreError(String(localized: "没找到 \(TaskInfo.name(engine.rawValue)) 的命令行工具。先在终端里装好并登录。")) }
            if run.stopping { run.ended = .now; return }
            let key = "run.session.\(engine.rawValue).\(path)"
            let session = UserDefaults.standard.string(forKey: key)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.currentDirectoryURL = URL(fileURLWithPath: dir)
            p.arguments = Self.arguments(engine, access, session, prompt)
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = found.path
            for k in env.keys where k.hasPrefix("CLAUDE_CODE") || k == "CLAUDECODE" { env[k] = nil }
            p.environment = env
            let (out, err) = (Pipe(), Pipe())
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = err
            run.log = Self.logFile(id, engine)
            let (ends, ended) = AsyncStream<Int32>.makeStream()
            p.terminationHandler = { ended.yield($0.terminationStatus); ended.finish() }
            try p.run()
            run.process = p
            keepAwake()
            let reading = Task {
                for try await line in out.fileHandleForReading.bytes.lines { self.read(line, run, key) }
            }
            let failing = Task { for try await line in err.fileHandleForReading.bytes.lines { run.errors = String((run.errors + line + "\n").suffix(2000)) } }
            let limit = Task {
                try await Task.sleep(for: .seconds(Self.minutes * 60))
                run.problem = String(localized: "超过 \(Self.minutes) 分钟，已停下")
                Self.kill(run, hard: false)
            }
            Task {
                var code: Int32 = 0
                for await c in ends { code = c }
                limit.cancel()
                // 进程没了，管道里可能还剩几行；它留下的子进程攥着管道时不能一直等
                try? await Task.sleep(for: .milliseconds(400))
                reading.cancel()
                failing.cancel()
                if run.stopping { run.problem = String(localized: "已手动停止") } else if code != 0, run.problem == nil {
                    run.problem = run.errors.split(separator: "\n").last.map(String.init) ?? String(localized: "异常退出（\(Int(code))）")
                    // 续不上的旧会话不再用，下次从头开始
                    if session != nil { UserDefaults.standard.removeObject(forKey: key) }
                }
                run.ended = .now
                try? run.log?.close()
                keepAwake()
            }
        } catch {
            run.ended = .now
            run.problem = error.localizedDescription
            throw error
        }
    }

    private static func arguments(_ engine: Engine, _ access: Access, _ session: String?, _ prompt: String) -> [String] {
        let me = Bundle.main.executablePath ?? ""
        let mcp = ["mcp", "--as", engine.rawValue]
        var env: [String: String] = [:]
        #if DEBUG
        if let root = ProcessInfo.processInfo.environment["CN_ROOT"] { env["CN_ROOT"] = root }
        #endif
        func json(_ v: Any) -> String { (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        switch engine {
        case .claude:
            // 只接我们自己的 MCP：用户装的别的连接器（邮件、日历……）这里一概用不上
            var a = ["-p", prompt, "--output-format", "stream-json", "--verbose", "--max-turns", "\(turns)", "--strict-mcp-config",
                     "--mcp-config", json(["mcpServers": ["cloud-notebook": ["command": me, "args": mcp, "env": env]]]),
                     "--allowedTools", "mcp__cloud-notebook",
                     "--permission-mode", access == .look ? "manual" : access == .edit ? "acceptEdits" : "auto"]
            if access == .look { a += ["--disallowedTools", "Edit,Write,NotebookEdit,Bash"] }
            if access == .edit { a += ["--disallowedTools", "Bash"] }
            if let session { a += ["--resume", session] }
            return a
        case .codex:
            // 沙盒写成配置项：`exec` 和 `exec resume` 都认
            var a = ["exec"]
            if session != nil { a.append("resume") }
            a += ["--json", "--skip-git-repo-check", "-c", "sandbox_mode=\"\(access == .look ? "read-only" : "workspace-write")\"",
                  "-c", "mcp_servers.cloud-notebook.command=\(json(me))", "-c", "mcp_servers.cloud-notebook.args=\(json(mcp))"]
            if !env.isEmpty { a += ["-c", "mcp_servers.cloud-notebook.env={" + env.map { "\($0.key)=\(json($0.value))" }.joined(separator: ",") + "}"] }
            if let session { a.append(session) }
            return a + [prompt]
        }
    }

    /// 从访达启动的应用拿不到终端里的 PATH：问一次登录 shell
    private static var shellPath: String?
    private static func locate(_ engine: Engine) async -> (exe: String?, path: String) {
        if shellPath == nil {
            shellPath = await Task.detached { () -> String in
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lic", "print -r -- \"@@$PATH@@\""]
                p.standardInput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                let out = Pipe()
                p.standardOutput = out
                guard (try? p.run()) != nil else { return "" }
                // 启动脚本卡住时不陪着等
                DispatchQueue.global().asyncAfter(deadline: .now() + 8) { if p.isRunning { p.terminate() } }
                let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                return text.firstMatch(of: /@@(.*)@@/).map { String($0.1) } ?? ""
            }.value
        }
        let home = NSHomeDirectory()
        var dirs = (shellPath ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for d in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !dirs.contains(d) { dirs.append(d) }
        return (dirs.map { "\($0)/\(engine.rawValue)" }.first { FileManager.default.isExecutableFile(atPath: $0) }, dirs.joined(separator: ":"))
    }

    /// 连它启动的子进程一起停。先好好说，五秒后还在就强行结束
    private static func kill(_ run: Run, hard: Bool) {
        guard let p = run.process, p.isRunning else { return }
        let all = family(p.processIdentifier)
        for pid in all { Darwin.kill(pid, SIGTERM) }
        if hard { return }
        Task {
            try? await Task.sleep(for: .seconds(5))
            if p.isRunning { for pid in family(p.processIdentifier) { Darwin.kill(pid, SIGKILL) } }
        }
    }
    private static func family(_ root: pid_t) -> [pid_t] {
        var out = [root]
        var i = 0
        while i < out.count, out.count < 500 {
            var kids = [pid_t](repeating: 0, count: 256)
            let n = proc_listchildpids(out[i], &kids, Int32(kids.count * MemoryLayout<pid_t>.size))
            if n > 0 { out += kids.prefix(Int(n)).filter { $0 > 0 && !out.contains($0) } }
            i += 1
        }
        return out
    }

    /// 有活在跑时不让电脑因为闲置睡过去
    private func keepAwake() {
        let busy = runs.values.contains(where: \.live)
        if busy, awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "AI task running") }
        if !busy, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
    }

    // MARK: 用户回了话，接着做

    private func watch() {
        guard watching == nil else { return }
        watching = Task {
            while !armed.isEmpty, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                for (path, a) in armed where runs[path]?.live != true { await proceed(path, a) }
            }
            watching = nil
        }
    }

    private func proceed(_ path: String, _ a: Armed) async {
        guard let d: TaskDetail = try? await Core.call("task_read", ["path": path]), armed[path] != nil else { return }
        if d.state == "done" || d.state == "cancelled" || d.assignee != a.engine.rawValue { armed[path] = nil; return }
        guard d.log.count > a.seen, d.state == "doing", let last = d.log.last, last.by == "me", last.kind == "reply" || last.kind == "comment" else { return }
        guard a.left > 0, let dir = runs[path]?.folder else { armed[path] = nil; return }
        armed[path]?.left -= 1
        armed[path]?.seen = d.log.count
        do { try await launch(path, d.id, a.engine, a.access, dir, "The user has answered. " + Self.workPrompt(d.id)) } catch {
            // 别的任务正占着这个目录：这次不算，等它空出来
            if runs.values.contains(where: { $0.live && $0.folder == dir }) { armed[path]?.left += 1; armed[path]?.seen = a.seen }
        }
    }

    /// 回话后会自动接着做吗
    func follows(_ path: String) -> Bool { armed[path] != nil }

    // MARK: 看它在做什么

    private func read(_ raw: String, _ run: Run, _ key: String) {
        guard let d = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return }
        if let s = d["thread_id"] as? String ?? (d["subtype"] as? String == "init" ? d["session_id"] as? String : nil) { UserDefaults.standard.set(s, forKey: key) }
        for (text, bad) in Self.describe(d) {
            let t = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
            if t.isEmpty { continue }
            run.lines.append(Line(id: (run.lines.last?.id ?? 0) + 1, text: t, bad: bad))
            if run.lines.count > 600 { run.lines.removeFirst(100) }
            try? run.log?.write(contentsOf: Data((Date.now.formatted(date: .omitted, time: .standard) + "  " + t + "\n").utf8))
        }
        if d["type"] as? String == "result", d["is_error"] as? Bool == true {
            run.problem = d["subtype"] as? String == "error_max_turns" ? String(localized: "做满 \(Self.turns) 轮，已停下") : (d["result"] as? String ?? d["subtype"] as? String)
        }
        if d["type"] as? String == "turn.failed", let e = d["error"] as? [String: Any] { run.problem = e["message"] as? String }
    }

    /// 两家的事件格式，各挑出值得看的
    static func describe(_ d: [String: Any]) -> [(String, Bool)] {
        func brief(_ input: Any?) -> String {
            let i = input as? [String: Any] ?? [:]
            for k in ["command", "file_path", "pattern", "task", "title", "path", "url", "query", "description"] { if let v = i[k] as? String { return String(v.prefix(200)) } }
            return ""
        }
        func tool(_ name: String) -> String { name.replacingOccurrences(of: "mcp__cloud-notebook__", with: "") }
        switch d["type"] as? String {
        case "assistant":
            let content = (d["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.compactMap { c in
                if c["type"] as? String == "text", let t = c["text"] as? String { return (t, false) }
                if c["type"] as? String == "tool_use", let n = c["name"] as? String { return ("▸ \(tool(n))  \(brief(c["input"]))", false) }
                return nil
            }
        case "system" where d["subtype"] as? String == "permission_denied":
            return [(String(localized: "没有权限，已拦下：\(d["tool_name"] as? String ?? "")"), true)]
        case "item.started", "item.completed":
            let started = d["type"] as? String == "item.started"
            guard let item = d["item"] as? [String: Any] else { return [] }
            switch item["type"] as? String {
            case "agent_message" where !started: return [(item["text"] as? String ?? "", false)]
            case "command_execution" where started: return [("▸ \(item["command"] as? String ?? "")", false)]
            case "mcp_tool_call" where started: return [("▸ \(item["tool"] as? String ?? "")  \(brief(item["arguments"]))", false)]
            case "file_change" where !started:
                return (item["changes"] as? [[String: Any]] ?? []).map { ("▸ \($0["kind"] as? String ?? "")  \($0["path"] as? String ?? "")", false) }
            case "error" where !started: return [(item["message"] as? String ?? "", true)]
            default: return []
            }
        case "error": return [(d["message"] as? String ?? "", true)]
        default: return []
        }
    }

    /// 日志只留在这台 Mac 上，不进笔记库：里面可能有命令和文件内容
    static var logs: URL {
        var test = false
        #if DEBUG
        test = ProcessInfo.processInfo.environment["CN_ROOT"] != nil
        #endif
        return Library.dataFolder(test: test).appendingPathComponent("runs")
    }
    private static func logFile(_ id: String, _ engine: Engine) -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let old = ((try? fm.contentsOfDirectory(atPath: logs.path)) ?? []).sorted()
        for f in old.dropLast(49) { try? fm.removeItem(at: logs.appendingPathComponent(f)) }
        let stamp = Date.now.formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .current))
        let url = logs.appendingPathComponent("\(stamp)-\(id)-\(engine.rawValue).log")
        fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        return try? FileHandle(forWritingTo: url)
    }
}

/// 任务页里的那一条：开始、正在做什么、停止
struct RunBar: View {
    @Environment(Runner.self) private var runner
    @Environment(Library.self) private var library
    let path: String
    let info: TaskInfo
    @AppStorage("run.access") private var access = Runner.Access.edit.rawValue
    @State private var showLog = false
    @State private var starting = false

    private var run: Runner.Run? { runner.runs[path] }

    var body: some View {
        HStack(spacing: 10) {
            if let run, run.live {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text("\(TaskInfo.name(run.engine.rawValue)) 正在做").fontWeight(.semibold)
                        Text(run.began, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if let l = run.lines.last { Text(verbatim: l.text).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail) }
                }
                Spacer(minLength: 8)
                Button("日志") { showLog = true }
                Button("停止", role: .destructive) { runner.stop(path) }
            } else {
                if let run { Image(systemName: run.problem == nil ? "checkmark.circle" : "exclamationmark.circle").foregroundStyle(run.problem == nil ? .green : .orange) }
                Text(status).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                if run != nil { Button("日志") { showLog = true } }
                if let engine = Runner.next(info) {
                    Picker("权限", selection: $access) { ForEach(Runner.Access.allCases) { Text($0.label).tag($0.rawValue) } }.labelsHidden().fixedSize()
                    Button { start(engine) } label: { Label(title(engine), systemImage: "play.fill") }.buttonStyle(.borderedProminent).disabled(starting)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .sheet(isPresented: $showLog) { if let run { RunLog(run: run) } }
    }

    private var status: String {
        if let p = run?.problem { return p }
        if run != nil, runner.follows(path), info.myTurn { return String(localized: "停下来等你。你回复后它会接着做。") }
        if run != nil { return String(localized: "这一轮结束了") }
        if Runner.next(info) == nil, !info.myTurn { return String(localized: "只有交给 Claude 或 Codex 的任务能从这里开始") }
        return info.myTurn ? String(localized: "轮到你了") : String(localized: "在这台 Mac 上启动，用你自己的额度")
    }

    private func title(_ e: Runner.Engine) -> LocalizedStringKey {
        let name = TaskInfo.name(e.rawValue)
        return info.state == .waiting ? "叫 \(name) 来回答" : info.state == .doing ? "让 \(name) 继续" : "让 \(name) 开始"
    }

    private func start(_ e: Runner.Engine) {
        starting = true
        Task {
            do { try await runner.start(path, e, Runner.Access(rawValue: access) ?? .edit) } catch { library.problem = error.localizedDescription }
            starting = false
        }
    }
}

struct RunLog: View {
    @Environment(\.dismiss) private var dismiss
    let run: Runner.Run
    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(run.lines) { l in
                            Text(verbatim: l.text).font(l.text.hasPrefix("▸") ? .callout.monospaced() : .callout)
                                .foregroundStyle(l.bad ? AnyShapeStyle(.red) : l.text.hasPrefix("▸") ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id(l.id)
                        }
                        if let p = run.problem { Text(p).foregroundStyle(.orange) }
                    }
                    .padding()
                }
                .onAppear { proxy.scrollTo(run.lines.last?.id, anchor: .bottom) }
                .onChange(of: run.lines.last?.id) { _, id in proxy.scrollTo(id, anchor: .bottom) }
            }
            .overlay { if run.lines.isEmpty && run.live { ProgressView() } }
            .navigationTitle("\(run.task) · \(TaskInfo.name(run.engine.rawValue))")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .cancellationAction) { Button("在访达里显示") { NSWorkspace.shared.open(Runner.logs) } }
            }
        }
        .frame(width: 680, height: 520)
    }
}
#endif
