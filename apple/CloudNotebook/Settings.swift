import SwiftUI

/// 设置。只管这台设备；笔记和证件夹本身跟着 iCloud 走
@MainActor
@Observable
final class AppSettings {
    enum Look: String, CaseIterable { case system, light, dark }

    private static let d = UserDefaults.standard
    private static func number(_ k: String, _ def: Double) -> Double { d.object(forKey: k) as? Double ?? def }
    private static func flag(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }

    var look = Look(rawValue: d.string(forKey: "look") ?? "") ?? .system { didSet { Self.d.set(look.rawValue, forKey: "look") } }
    var font = d.string(forKey: "font") ?? "system" { didSet { Self.d.set(font, forKey: "font"); changed?() } }
    var fontSize = number("fontSize", 16) { didSet { Self.d.set(fontSize, forKey: "fontSize"); changed?() } }
    var lineHeight = number("lineHeight", 1.7) { didSet { Self.d.set(lineHeight, forKey: "lineHeight"); changed?() } }
    var showHeadingLevel = flag("showHeadingLevel", true) { didSet { Self.d.set(showHeadingLevel, forKey: "showHeadingLevel"); changed?() } }
    var theme = d.string(forKey: "theme") ?? "coral" { didSet { Self.d.set(theme, forKey: "theme"); changed?() } }
    /// Mac：浅色外观下侧边栏也用深色，和旧版一样
    var darkSidebar = flag("darkSidebar", true) { didSet { Self.d.set(darkSidebar, forKey: "darkSidebar") } }
    /// 编辑区底下那条完整的格式栏
    var formatBar = flag("formatBar", false) { didSet { Self.d.set(formatBar, forKey: "formatBar") } }
    var palette: Theme { Theme.named(theme) }
    /// 离开应用多少分钟后，加密笔记和证件夹重新上锁
    var lockMinutes = Int(number("lockMinutes", 5)) { didSet { Self.d.set(Double(lockMinutes), forKey: "lockMinutes") } }
    var exportTemplate = d.string(forKey: "exportTemplate") ?? "clean" { didSet { Self.d.set(exportTemplate, forKey: "exportTemplate") } }

    /// 编辑器那边要跟着变时调用
    @ObservationIgnored var changed: (() -> Void)?

    /// 给编辑器的，字段名和桌面版的偏好一样
    var editorPrefs: [String: Any] {
        ["fontFamily": font, "fontSize": fontSize, "lineHeight": lineHeight, "showHeadingLevel": showHeadingLevel, "theme": theme, "appearance": "system"]
    }

    var colorScheme: ColorScheme? { look == .light ? .light : look == .dark ? .dark : nil }
}

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(Library.self) private var library
    @Environment(Safe.self) private var safe
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var changingPassword = false

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("外观") {
                Picker("深浅", selection: $settings.look) {
                    Text("跟随系统").tag(AppSettings.Look.system)
                    Text("浅色").tag(AppSettings.Look.light)
                    Text("深色").tag(AppSettings.Look.dark)
                }
                LabeledContent("主题") {
                    HStack(spacing: 10) {
                        ForEach(Theme.all) { t in
                            Button { settings.theme = t.id } label: {
                                Circle().fill(t.accent).frame(width: 24, height: 24)
                                    .overlay { if t.id == "paper" { Circle().strokeBorder(t.editor, lineWidth: 5) } }
                                    .overlay { if settings.theme == t.id { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
                            }
                            .buttonStyle(.plain).accessibilityLabel(Text(t.name))
                        }
                    }
                }
                #if os(macOS)
                Toggle("浅色外观下用深色侧边栏", isOn: $settings.darkSidebar)
                #endif
            }
            Section("正文排版") {
                Picker("字体", selection: $settings.font) {
                    Text("系统默认").tag("system")
                    Text("宋体").tag("serif")
                    Text("等宽").tag("mono")
                }
                Stepper(value: $settings.fontSize, in: 12...26, step: 1) { LabeledContent("字号", value: "\(Int(settings.fontSize))") }
                Stepper(value: $settings.lineHeight, in: 1.2...2.4, step: 0.1) { LabeledContent("行距", value: settings.lineHeight.formatted(.number.precision(.fractionLength(1)))) }
                Toggle("标题左边显示级别", isOn: $settings.showHeadingLevel)
            }
            Section {
                Picker("离开后自动上锁", selection: $settings.lockMinutes) {
                    Text("立即").tag(0)
                    Text("1 分钟").tag(1)
                    Text("5 分钟").tag(5)
                    Text("15 分钟").tag(15)
                }
                Button("修改证件夹的主密码") { changingPassword = true }.disabled(safe.phase != .open)
            } header: { Text("安全") } footer: {
                Text(safe.phase == .open ? "上锁对加密笔记和证件夹都有效。" : "上锁对加密笔记和证件夹都有效。要改主密码，先打开证件夹解锁。")
            }
            Section("笔记库") {
                LabeledContent("位置") { Text(library.usingICloud ? "iCloud 云盘" : "只在这台设备上") }
                if !library.usingICloud { Text("登录 iCloud 并打开 iCloud 云盘后，重新打开应用，笔记就会和其它设备同步。").font(.footnote).foregroundStyle(.secondary) }
            }
            Section("其它") {
                #if os(iOS)
                Button("语言（在系统设置里改）") { if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) } }
                #endif
                Link("源代码（GitHub）", destination: URL(string: "https://github.com/xingguiyu/cloud-notebook")!)
                LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("设置")
        .tint(settings.palette.accent)
        .sheet(isPresented: $changingPassword) { ChangeSafePassword() }
        #if os(iOS)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        #else
        .frame(width: 480, height: 620)
        #endif
    }
}

/// 改证件夹的主密码，或者换一把恢复密钥
struct ChangeSafePassword: View {
    @Environment(Safe.self) private var safe
    @Environment(\.dismiss) private var dismiss
    @State private var old = ""
    @State private var new = ""
    @State private var again = ""
    @State private var hint = ""
    @State private var message = ""
    @State private var busy = false
    @State private var recovery: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("现在的主密码", text: $old)
                    SecureField("新的主密码", text: $new)
                    SecureField("再输一次", text: $again)
                    TextField("密码提示（可不填）", text: $hint)
                    Button { change() } label: { if busy { ProgressView() } else { Text("修改") } }.disabled(busy || old.isEmpty || new.isEmpty)
                } footer: { if !message.isEmpty { Text(message).foregroundStyle(.red) } }
                Section {
                    if let recovery { Text(recovery).font(.body.monospaced()).textSelection(.enabled) } else { Button("换一把恢复密钥") { renew() } }
                } footer: { Text(recovery == nil ? "换了以后，以前抄下来的那把就不能用了。" : "旧的已经失效。请把这一把抄下来放在安全的地方，它只显示这一次。") }
            }
            .formStyle(.grouped)
            .navigationTitle("修改主密码")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 420, height: 400)
        #endif
        .modifier(PrivacyCover())
    }

    private func change() {
        guard new == again else { message = String(localized: "两次输入的密码不一样"); return }
        run {
            try await Core.run("safe_change_password", ["old": old, "password": new, "hint": hint])
            await safe.refresh()
            dismiss()
        }
    }
    private func renew() { run { recovery = try await Core.call("safe_new_recovery") } }
    private func run(_ f: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = ""
        Task {
            do { try await f() } catch { message = error.localizedDescription }
            busy = false
        }
    }
}
