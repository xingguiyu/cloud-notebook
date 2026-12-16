import PDFKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 证件夹的列表一侧：没解锁时是解锁界面，解锁后按类别列出条目
struct SafeListView: View {
    @Environment(Safe.self) private var safe
    @Binding var selection: String?
    @Binding var scope: Scope
    let pushes: Bool
    @State private var query = ""
    @State private var editing: SafeItem?
    /// 正在看哪个项目，nil 是全部
    @State private var project: String?

    private var shown: [SafeItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return safe.entries.filter { it in
            (project == nil || it.project == project)
                && (q.isEmpty || ([it.title, it.category, it.notes, it.def.name] + it.def.fields.filter { $0.kind != "secret" && $0.kind != "totp" }.map { it[$0.key] } + it.extra.filter { !$0.secret }.map { $0.label + $0.value })
                    .contains { $0.localizedCaseInsensitiveContains(q) })
        }
    }

    var body: some View {
        Group {
            switch safe.phase {
            case .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .setup, .locked: SafeGate()
            case .open: list
            }
        }
        .navigationTitle(safe.item(project)?.title ?? String(localized: "证件夹"))
        .toolbar { items }
        .task { await safe.refresh() }
        .sheet(item: $editing) { SafeEditor(item: $0, isNew: true) { selection = $0.id } }
        .alert("出了点问题", isPresented: Binding(get: { safe.problem != nil }, set: { if !$0 { safe.problem = nil } })) { Button("好") {} } message: { Text(safe.problem ?? "") }
        // 切换应用时系统会给界面拍快照：别把证件拍进去
        .modifier(PrivacyCover())
    }

    private var list: some View {
        List(selection: pushes ? .constant(nil) : $selection) {
            let due = shown.filter { $0.expiry != nil }
            let starred = shown.filter(\.favorite)
            if !due.isEmpty { Section("快到期") { ForEach(due) { row($0) } } }
            if !starred.isEmpty { Section("常用") { ForEach(starred) { row($0) } } }
            ForEach(SafeTypes.shared.groups) { g in
                let list = shown.filter { $0.def.group == g.id && $0.expiry == nil && !$0.favorite }
                if !list.isEmpty { Section(g.name) { ForEach(list) { row($0) } } }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .refreshable { await safe.refresh() }
        #endif
        .searchable(text: $query, prompt: "搜索证件夹")
        .overlay {
            if shown.isEmpty {
                ContentUnavailableView(query.isEmpty ? "还没有条目" : "没有找到", systemImage: query.isEmpty ? "lock.shield" : "magnifyingglass", description: Text(query.isEmpty ? "点右上角的加号，添加证件、银行卡、密码或密钥" : ""))
            }
        }
    }

    @ViewBuilder
    private func row(_ it: SafeItem) -> some View {
        let label = HStack(spacing: 12) {
            Image(systemName: it.def.icon).font(.title3).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(it.title).font(.headline).lineLimit(1)
                Text(it.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let e = it.expiry { Text(e == .expired ? "已过期" : "快到期").font(.caption).foregroundStyle(e == .expired ? .red : .orange) }
        }
        if pushes {
            Button { selection = it.id } label: { label.contentShape(Rectangle()) }.buttonStyle(.plain)
        } else {
            label.tag(it.id)
        }
    }

    @ToolbarContentBuilder
    private var items: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) { ScopeMenu(scope: $scope) }
        #endif
        if safe.phase == .open {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    ForEach(SafeTypes.shared.groups) { g in
                        Menu(g.name) {
                            ForEach(SafeTypes.shared.types.filter { $0.group == g.id }) { t in
                                Button {
                                    var it = SafeItem(type: t.id)
                                    if let project, t.id != "project" { it.project = project }
                                    editing = it
                                } label: { Label(t.name, systemImage: t.icon) }
                            }
                        }
                    }
                } label: { Label("添加", systemImage: "plus") }
                Menu {
                    if !safe.projects.isEmpty {
                        Picker("项目", selection: $project) {
                            Text("全部条目").tag(String?.none)
                            ForEach(safe.projects) { Text($0.title).tag(Optional($0.id)) }
                        }
                        .pickerStyle(.inline)
                        if let p = project { Button { selection = p } label: { Label("项目信息", systemImage: "info.circle") } }
                        Divider()
                    }
                    if let name = Safe.biometryName {
                        Toggle("用\(name)解锁", isOn: Binding(get: { safe.biometric }, set: { on in if on { Task { await safe.enableBiometric() } } else { safe.disableBiometric() } }))
                    }
                    Button { selection = nil; Task { await safe.lock() } } label: { Label("立即上锁", systemImage: "lock") }
                } label: { Label("更多", systemImage: "ellipsis") }
            }
        }
    }
}

/// 不在前台时盖住内容
struct PrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.overlay {
            #if os(iOS)
            if phase != .active { Rectangle().fill(.background).ignoresSafeArea() }
            #endif
        }
    }
}

/// 设主密码 / 解锁 / 用恢复密钥重设
struct SafeGate: View {
    @Environment(Safe.self) private var safe
    @State private var password = ""
    @State private var again = ""
    @State private var hint = ""
    @State private var key = ""
    @State private var recovering = false
    @State private var message = ""
    @State private var busy = false
    @State private var recovery: String?
    @State private var asked = false

    private var isNew: Bool { safe.phase == .setup }

    var body: some View {
        Form {
            if let recovery {
                Section {
                    Text(recovery).font(.body.monospaced()).textSelection(.enabled)
                    Button("我已经抄下来了") { Task { self.recovery = nil; await safe.refresh() } }
                } header: { Text("恢复密钥") } footer: {
                    Text("忘记主密码时只有它能找回证件夹。它只显示这一次，请抄下来放在安全的地方，不要只存在这台手机上。")
                }
            } else {
                Section {
                    if recovering { TextField("恢复密钥", text: $key).autocorrectionDisabled() }
                    SecureField(recovering ? "新的主密码" : "主密码", text: $password).onSubmit(submit)
                    if isNew || recovering { SecureField("再输一次", text: $again) }
                    if isNew { TextField("密码提示（可不填）", text: $hint) }
                    Button(action: submit) { if busy { ProgressView() } else { Text(isNew ? "建立证件夹" : recovering ? "重设主密码" : "解锁") } }
                        .disabled(busy || password.isEmpty)
                    if !isNew, !recovering, safe.biometric, let name = Safe.biometryName {
                        Button("用\(name)解锁") { Task { await safe.unlockWithBiometric() } }
                    }
                } header: {
                    Label(isNew ? "给证件夹设一个主密码" : "证件夹已锁定", systemImage: "lock.shield")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if !message.isEmpty { Text(message).foregroundStyle(.red) }
                        if isNew { Text("证件、密码和密钥用它加密后再同步，至少 8 位。它和加密笔记的密码是分开的。") }
                        if !isNew, !recovering, !safe.hint.isEmpty { Text("提示：\(safe.hint)") }
                        if !isNew { Button(recovering ? "返回用主密码解锁" : "忘了主密码？") { recovering.toggle(); message = "" }.font(.footnote) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            // 进来先试一次指纹 / 面容；取消了就不再自动弹
            if !asked, !isNew, safe.biometric, Safe.biometryName != nil { asked = true; await safe.unlockWithBiometric() }
        }
    }

    private func submit() {
        guard !busy else { return }
        message = ""
        if (isNew || recovering) && password != again { message = String(localized: "两次输入的密码不一样"); return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if isNew { recovery = try await safe.setup(password, hint: hint) }
                else if recovering { try await safe.recover(key, newPassword: password) }
                else { try await safe.unlock(password) }
            } catch { message = error.localizedDescription }
        }
    }
}

// MARK: 看一个条目

struct SafeDetail: View {
    @Environment(Safe.self) private var safe
    @Environment(\.dismiss) private var dismiss
    let id: String
    var listHidden: Binding<Bool>?
    @State private var editing: SafeItem?
    @State private var deleting = false
    @State private var shown: Set<String> = []
    @State private var copied: String?
    @State private var viewing: SafeFile?

    var body: some View {
        if let it = safe.item(id) {
            Form {
                let photos = it.files.filter { $0.slot != nil }
                let files = it.files.filter { $0.slot == nil }
                if !photos.isEmpty {
                    Section {
                        ScrollView(.horizontal) {
                            HStack(spacing: 12) { ForEach(photos) { f in Button { viewing = f } label: { Thumb(file: f) }.buttonStyle(.plain) } }
                        }
                        .scrollIndicators(.hidden)
                    }
                }
                let fields = it.def.fields.filter { !it[$0.key].isEmpty }
                if !fields.isEmpty { Section { ForEach(fields, id: \.key) { f in field(f.name, it[f.key], kind: f.kind, key: f.key, expiry: f.key == it.def.expiry ? it.expiry : nil) } } }
                if !it.extra.isEmpty { Section { ForEach(Array(it.extra.enumerated()), id: \.offset) { i, e in field(e.label, e.value, kind: e.secret ? "secret" : nil, key: "extra\(i)") } } }
                if !files.isEmpty {
                    Section("附件") {
                        ForEach(files) { f in
                            Button { viewing = f } label: {
                                HStack { Image(systemName: "paperclip"); Text(f.name).lineLimit(1); Spacer(); Text(Int64(f.size), format: .byteCount(style: .file)).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                if !it.notes.isEmpty { Section("备注") { Text(it.notes).textSelection(.enabled) } }
                if !it.envText.isEmpty { Section { Button { copy("env", it.envText, secret: true) } label: { Label(copied == "env" ? "已复制，30 秒后清除" : "复制成 .env 格式", systemImage: "terminal") } } }
                Section { Button("删除这个条目", role: .destructive) { deleting = true } }
            }
            .formStyle(.grouped)
            .navigationTitle(it.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                if let listHidden { ToolbarItem(placement: .topBarLeading) { HideListButton(hidden: listHidden) } }
                #endif
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { var x = it; x.favorite.toggle(); Task { await store(x) } } label: { Label(it.favorite ? "取消常用" : "设为常用", systemImage: it.favorite ? "star.fill" : "star") }
                    Button { editing = it } label: { Label("编辑", systemImage: "pencil") }
                }
            }
            .sheet(item: $editing) { SafeEditor(item: $0, isNew: false) { _ in } }
            .sheet(item: $viewing) { FileViewer(file: $0) }
            .confirmationDialog("删除「\(it.title)」？", isPresented: $deleting, titleVisibility: .visible) {
                Button("删除", role: .destructive) { Task { await safe.delete(it); dismiss() } }
            } message: { Text("附件也会一起删除，不进回收站，不能恢复。") }
            .modifier(PrivacyCover())
        } else {
            ContentUnavailableView(safe.phase == .open ? "没有打开的条目" : "证件夹已锁定", systemImage: "lock.shield")
        }
    }

    private func store(_ it: SafeItem) async { do { try await safe.save(it) } catch { safe.problem = error.localizedDescription } }

    private func copy(_ key: String, _ value: String, secret: Bool) {
        Clipboard.copy(value, secret: secret)
        copied = key
        Task { try? await Task.sleep(for: .seconds(2)); if copied == key { copied = nil } }
    }

    /// 点一下复制。密码这类先打码，点眼睛才显示
    @ViewBuilder
    private func field(_ label: String, _ value: String, kind: String?, key: String, expiry: SafeItem.Expiry? = nil) -> some View {
        if kind == "totp" {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                if let c = TOTP.code(value, at: t.date) {
                    fieldRow(String(localized: "验证码"), copied == key ? String(localized: "已复制") : c.code.prefix(3) + " " + c.code.suffix(3), mono: true) { Text("\(c.remaining)").monospacedDigit().foregroundStyle(c.remaining <= 5 ? .red : .secondary) }
                        .onTapGesture { copy(key, c.code, secret: true) }
                } else { fieldRow(label, String(localized: "密钥格式不对"), mono: false) { EmptyView() } }
            }
        } else {
            let secret = kind == "secret"
            fieldRow(label, copied == key ? (secret ? String(localized: "已复制，30 秒后清除") : String(localized: "已复制")) : secret && !shown.contains(key) ? "••••••••" : value, mono: secret || kind == "code") {
                if secret {
                    Button { shown.formSymmetricDifference([key]) } label: { Image(systemName: shown.contains(key) ? "eye.slash" : "eye") }
                        .buttonStyle(.borderless).accessibilityLabel(shown.contains(key) ? "隐藏" : "显示")
                } else if kind == "url", let u = URL(string: value.contains("://") ? value : "https://" + value), ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
                    Link(destination: u) { Image(systemName: "arrow.up.right.square") }.accessibilityLabel("打开网址")
                } else if let expiry { Text(expiry == .expired ? "已过期" : "快到期").font(.caption).foregroundStyle(expiry == .expired ? .red : .orange) }
            }
            .onTapGesture { copy(key, value, secret: secret) }
            .accessibilityHint("点两下复制")
        }
    }

    private func fieldRow(_ label: String, _ value: some StringProtocol, mono: Bool, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(value).font(mono ? .body.monospaced() : .body)
            }
            Spacer()
            trailing()
        }
        .contentShape(Rectangle())
    }
}

/// 附件缩略图：解密后只在内存里缩小显示
struct Thumb: View {
    let file: SafeFile
    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() } else { Rectangle().fill(.quaternary).overlay { Image(systemName: file.mime == "application/pdf" ? "doc.richtext" : "photo").foregroundStyle(.secondary) } }
            }
            .frame(width: 180, height: 114)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            if let slot = file.slot { Text(SafeTypes.word(slot)).font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: file.id) {
            guard file.mime.hasPrefix("image/"), let data = try? await Core.safeFile(file.id) else { return }
            image = await Task.detached { () -> CGImage? in
                guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 600, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
            }.value
        }
    }
}

/// 看附件。解密后的内容只在内存里，不写临时文件；要存到外面得自己点「导出」
struct FileViewer: View {
    @Environment(\.dismiss) private var dismiss
    let file: SafeFile
    @State private var data: Data?
    @State private var message = ""
    @State private var exporting = false
    @State private var zoom = 1.0
    @GestureState private var pinch = 1.0

    struct Export: FileDocument {
        static let readableContentTypes = [UTType.data]
        let data: Data
        init(_ data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
        func fileWrapper(configuration: WriteConfiguration) -> FileWrapper { FileWrapper(regularFileWithContents: data) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let data {
                    if file.mime.hasPrefix("image/"), let image = picture(data) {
                        GeometryReader { geo in
                            ScrollView([.horizontal, .vertical]) {
                                image.resizable().scaledToFit().frame(width: geo.size.width * zoom * pinch, height: geo.size.height * zoom * pinch)
                            }
                            .gesture(MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }.onEnded { zoom = min(6, max(1, zoom * $0.magnification)) })
                            .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2.5 } }
                        }
                    } else if file.mime == "application/pdf", let doc = PDFDocument(data: data) {
                        PDFPage(document: doc)
                    } else if data.count < 200_000, let text = String(data: data, encoding: .utf8) {
                        ScrollView { Text(text).font(.footnote.monospaced()).textSelection(.enabled).padding().frame(maxWidth: .infinity, alignment: .leading) }
                    } else { ContentUnavailableView("这种文件不能在这里预览", systemImage: "doc", description: Text("可以导出后用别的应用打开")) }
                } else if message.isEmpty { ProgressView() } else { ContentUnavailableView(message, systemImage: "exclamationmark.triangle") }
            }
            .navigationTitle(file.slot.map(SafeTypes.word) ?? file.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button { exporting = true } label: { Label("导出", systemImage: "square.and.arrow.down") }.disabled(data == nil) }
            }
            .fileExporter(isPresented: $exporting, document: data.map(Export.init), contentType: UTType(mimeType: file.mime) ?? .data, defaultFilename: file.name) { if case .failure(let e) = $0 { message = e.localizedDescription } }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 520)
        #endif
        .modifier(PrivacyCover())
        .task { do { data = try await Core.safeFile(file.id) } catch { message = error.localizedDescription } }
    }

    private func picture(_ d: Data) -> Image? {
        #if os(iOS)
        UIImage(data: d).map(Image.init(uiImage:))
        #else
        NSImage(data: d).map(Image.init(nsImage:))
        #endif
    }
}

struct PDFPage: PlatformRepresentable {
    let document: PDFDocument
    private func make() -> PDFView {
        let v = PDFView()
        v.document = document
        v.autoScales = true
        return v
    }
    #if os(iOS)
    func makeUIView(context: Context) -> PDFView { make() }
    func updateUIView(_ v: PDFView, context: Context) {}
    #else
    func makeNSView(context: Context) -> PDFView { make() }
    func updateNSView(_ v: PDFView, context: Context) {}
    #endif
}
