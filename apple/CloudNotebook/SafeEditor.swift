import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import VisionKit
#endif

/// 新建或修改一个条目
struct SafeEditor: View {
    @Environment(Safe.self) private var safe
    @Environment(\.dismiss) private var dismiss
    @State var item: SafeItem
    let isNew: Bool
    let saved: (SafeItem) -> Void

    @State private var extra: [SafeExtra] = []
    @State private var loaded = false
    /// 这次编辑新加的附件：不保存就要删掉
    @State private var added: [String] = []
    /// 打开时就有的附件：移除的要等保存成功才真正删
    @State private var original: [String] = []
    /// 接下来选的文件放到哪个照片位；空串是普通附件
    @State private var slot = ""
    @State private var picking = false
    @State private var picked: PhotosPickerItem?
    @State private var importing = false
    @State private var scanning = false
    @State private var busy = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("名称", text: $item.title, prompt: Text(item.autoTitle)) } footer: { if !message.isEmpty { Text(message).foregroundStyle(.red) } }
                if let photos = item.def.photos { Section("照片") { ForEach(photos, id: \.self) { photo($0) } } }
                Section { ForEach(item.def.fields, id: \.key) { field($0) } }
                Section("其它信息") {
                    ForEach($extra) { $e in
                        HStack {
                            TextField("名称", text: $e.label).frame(maxWidth: 110)
                            Divider()
                            if e.secret { SecureField("内容", text: $e.value) } else { TextField("内容", text: $e.value) }
                            Button { e.secret.toggle() } label: { Image(systemName: e.secret ? "eye.slash" : "eye") }.buttonStyle(.borderless).accessibilityLabel("设为敏感内容")
                        }
                    }
                    .onDelete { extra.remove(atOffsets: $0) }
                    Button { extra.append(SafeExtra()) } label: { Label("加一项", systemImage: "plus") }
                }
                if item.type != "project" {
                    Section("归类") {
                        TextField("分类", text: $item.category, prompt: Text("如 公司A/合同"))
                        if !safe.projects.isEmpty {
                            Picker("所属项目", selection: $item.project) {
                                Text("无").tag("")
                                ForEach(safe.projects) { Text($0.title).tag($0.id) }
                            }
                        }
                    }
                }
                Section("附件") {
                    ForEach(item.files.filter { $0.slot == nil }) { f in
                        HStack { Image(systemName: "paperclip"); Text(f.name).lineLimit(1); Spacer(); removeButton(f) }
                    }
                    addMenu("") { Label("添加附件", systemImage: "plus") }
                }
                Section("备注") { TextField("备注", text: $item.notes, axis: .vertical).lineLimit(3...12).labelsHidden() }
            }
            .formStyle(.grouped)
            .disabled(busy)
            .navigationTitle(isNew ? "新建\(item.def.name)" : "编辑\(item.def.name)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancel) }
                ToolbarItem(placement: .confirmationAction) { Button("保存", action: save).disabled(busy) }
            }
            .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
            .onChange(of: picked) { _, p in
                picked = nil
                guard let p else { return }
                work {
                    guard let d = try await p.loadTransferable(type: Data.self) else { throw CoreError("读不到这张照片") }
                    try await add(d, name: String(localized: "照片") + ".jpg", type: p.supportedContentTypes.first ?? .jpeg)
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: slot.isEmpty ? [.item] : [.image, .pdf]) { r in
                work {
                    let url = try r.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size <= 100 << 20 else { throw CoreError("文件超过 100 MB") }
                    try await add(try Data(contentsOf: url), name: url.lastPathComponent, type: UTType(filenameExtension: url.pathExtension) ?? .data)
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $scanning) {
                DocumentScanner { pages in
                    scanning = false
                    work { for (i, p) in pages.enumerated() { try await add(p, name: String(localized: "扫描件") + (pages.count > 1 ? " \(i + 1)" : "") + ".jpg", type: .jpeg, slot: i == 0 ? slot : "") } }
                }
                .ignoresSafeArea()
            }
            #endif
        }
        // 下滑关掉会丢掉填了一半的内容
        .interactiveDismissDisabled()
        .modifier(PrivacyCover())
        #if os(macOS)
        .frame(width: 520, height: 640)
        #endif
        .onAppear {
            guard !loaded else { return }
            loaded = true
            extra = item.extra
            original = item.files.map(\.id)
        }
    }

    @ViewBuilder
    private func field(_ f: SafeType.Field) -> some View {
        let value = Binding(get: { item[f.key] }, set: { item[f.key] = $0 })
        let prompt = Text(f.hint)
        switch f.kind {
        case "date", "month": DateField(label: f.name, value: value, monthOnly: f.kind == "month")
        case "multiline": LabeledField(f.name) { TextField(f.name, text: value, prompt: prompt, axis: .vertical).lineLimit(1...8) }
        case "secret", "totp":
            LabeledField(f.name) {
                HStack {
                    TextField(f.name, text: value, prompt: prompt).font(.body.monospaced()).plainInput()
                    if f.key == "password" { Button { item[f.key] = randomPassword() } label: { Image(systemName: "dice") }.buttonStyle(.borderless).accessibilityLabel("生成强密码") }
                }
            }
        case "code", "url": LabeledField(f.name) { TextField(f.name, text: value, prompt: prompt).plainInput() }
        default: LabeledField(f.name) { TextField(f.name, text: value, prompt: prompt) }
        }
    }

    @ViewBuilder
    private func photo(_ name: String) -> some View {
        if let f = item.files.first(where: { $0.slot == name }) {
            HStack { Thumb(file: f); Spacer(); removeButton(f) }
        } else {
            addMenu(name) { Label("添加\(SafeTypes.word(name))", systemImage: "camera") }
        }
    }

    private func addMenu(_ name: String, @ViewBuilder label: () -> some View) -> some View {
        Menu(content: {
            #if os(iOS)
            if VNDocumentCameraViewController.isSupported { Button { slot = name; scanning = true } label: { Label("扫描", systemImage: "doc.viewfinder") } }
            #endif
            Button { slot = name; picking = true } label: { Label("从相册选", systemImage: "photo") }
            Button { slot = name; importing = true } label: { Label("从文件选", systemImage: "folder") }
        }, label: label)
    }

    private func removeButton(_ f: SafeFile) -> some View {
        Button(role: .destructive) { item.files.removeAll { $0.id == f.id } } label: { Image(systemName: "minus.circle.fill") }
            .buttonStyle(.borderless).foregroundStyle(.red).accessibilityLabel("移除\(f.slot.map(SafeTypes.word) ?? f.name)")
    }

    private func work(_ f: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = ""
        Task {
            do { try await f() } catch { message = error.localizedDescription }
            busy = false
        }
    }

    private func add(_ data: Data, name: String, type: UTType, slot s: String? = nil) async throws {
        let place = s ?? slot
        var (data, name, type) = (data, name, type)
        #if os(iOS)
        // HEIC 在别的系统上打不开，存成 JPEG
        if type.conforms(to: .image), ![UTType.jpeg, .png, .webP, .gif].contains(where: type.conforms(to:)), let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) {
            (data, name, type) = (jpeg, (name as NSString).deletingPathExtension + ".jpg", .jpeg)
        }
        #endif
        let f = try await safe.attach(data, name: name, mime: type.preferredMIMEType ?? "application/octet-stream", slot: place.isEmpty ? nil : place)
        added.append(f.id)
        item.files.append(f)
    }

    private func save() {
        work {
            item.extra = extra.filter { !$0.label.trimmingCharacters(in: .whitespaces).isEmpty || !$0.value.isEmpty }
            if item.title.trimmingCharacters(in: .whitespaces).isEmpty { item.title = item.autoTitle }
            item.category = item.category.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/")
            let done = try await safe.save(item)
            // 保存成功了才删：去掉的旧附件，和这次加了又去掉的
            let keep = Set(item.files.map(\.id))
            await safe.removeFiles((original + added).filter { !keep.contains($0) })
            saved(done)
            dismiss()
        }
    }

    private func cancel() {
        let drop = added
        Task { await safe.removeFiles(drop) }
        dismiss()
    }
}

/// 标签在上、输入框在下：字段名长短不一，排成一行会挤
struct LabeledField<Content: View>: View {
    let label: String
    let content: Content
    init(_ label: String, @ViewBuilder content: () -> Content) { (self.label, self.content) = (label, content()) }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            content.labelsHidden()
        }
    }
}

/// 日期存成 `2027-08-31` 或 `2027-08` 这样的文字，可以空着；认不出来的旧内容按文字改
struct DateField: View {
    let label: String
    @Binding var value: String
    let monthOnly: Bool

    private static func formatter(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.calendar = Calendar(identifier: .gregorian)
        d.dateFormat = f
        return d
    }
    private var format: DateFormatter { Self.formatter(monthOnly ? "yyyy-MM" : "yyyy-MM-dd") }

    var body: some View {
        if value.isEmpty {
            HStack { Text(label); Spacer(); Button("设置") { value = format.string(from: .now) }.buttonStyle(.borderless) }
        } else if let date = format.date(from: value) {
            HStack {
                DatePicker(label, selection: Binding(get: { date }, set: { value = format.string(from: $0) }), displayedComponents: .date)
                Button { value = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("清除\(label)")
            }
        } else {
            LabeledField(label) { TextField(label, text: $value) }
        }
    }
}

extension View {
    /// 号码、密钥、网址：不自动纠错、不自动大写
    func plainInput() -> some View {
        #if os(iOS)
        autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.asciiCapable)
        #else
        autocorrectionDisabled()
        #endif
    }
}

#if os(iOS)
/// 系统自带的文稿扫描：自动找边、拉正
struct DocumentScanner: UIViewControllerRepresentable {
    let done: ([Data]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let c = VNDocumentCameraViewController()
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let done: ([Data]) -> Void
        init(_ done: @escaping ([Data]) -> Void) { self.done = done }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            done((0..<scan.pageCount).compactMap { scan.imageOfPage(at: $0).jpegData(compressionQuality: 0.85) })
        }
        func documentCameraViewControllerDidCancel(_ c: VNDocumentCameraViewController) { done([]) }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFailWithError error: Error) { done([]) }
    }
}
#endif
