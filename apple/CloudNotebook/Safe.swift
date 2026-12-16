import CryptoKit
import LocalAuthentication
import SwiftUI

// MARK: 数据

/// 任意 JSON。条目按原样保存：这一版不认识的字段（更新的桌面版加的）读进来再写回去不能丢
enum JSONValue: Codable, Hashable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    /// 给 JSONSerialization 用的样子
    var any: Any {
        switch self {
        case .string(let v): v
        // 时间戳、文件大小都是整数，写成 1.7e12 的话核心按整数读就读不到了
        case .number(let v): v == v.rounded() && abs(v) < 9e15 ? Int64(v) as Any : v
        case .bool(let v): v
        case .array(let v): v.map(\.any)
        case .object(let v): v.mapValues(\.any)
        case .null: NSNull()
        }
    }
    func encode(to encoder: Encoder) throws { fatalError("用 any 转换，不走 Encoder") }

    var string: String? { if case .string(let v) = self { v } else { nil } }
    var number: Double? { if case .number(let v) = self { v } else { nil } }
    var array: [JSONValue] { if case .array(let v) = self { v } else { [] } }
    var object: [String: JSONValue] { if case .object(let v) = self { v } else { [:] } }
}

struct SafeFile: Identifiable, Hashable {
    var id: String
    var name: String
    var mime: String
    var size: Int
    /// 证件照片位（如「人像面」）；没有就是普通附件
    var slot: String?

    init(id: String, name: String, mime: String, size: Int, slot: String?) { (self.id, self.name, self.mime, self.size, self.slot) = (id, name, mime, size, slot) }
    init(_ j: JSONValue) {
        let o = j.object
        self.init(id: o["id"]?.string ?? "", name: o["name"]?.string ?? "", mime: o["mime"]?.string ?? "", size: Int(o["size"]?.number ?? 0), slot: o["slot"]?.string)
    }
    var json: JSONValue {
        var o: [String: JSONValue] = ["id": .string(id), "name": .string(name), "mime": .string(mime), "size": .number(Double(size))]
        if let slot { o["slot"] = .string(slot) }
        return .object(o)
    }
}

struct SafeExtra: Identifiable, Hashable {
    let id = UUID()
    var label = ""
    var value = ""
    var secret = false
}

struct SafeItem: Identifiable, Hashable, Decodable {
    private var raw: [String: JSONValue]

    init(from decoder: Decoder) throws { raw = try decoder.singleValueContainer().decode([String: JSONValue].self) }
    init(type: String) { raw = ["id": .string(UUID().uuidString.lowercased()), "type": .string(type), "fields": .object([:])] }

    var any: Any {
        var r = raw
        // 桌面版假定这些字段总是在
        for (k, v) in [("title", JSONValue.string("")), ("category", .string("")), ("notes", .string("")), ("extra", .array([])), ("files", .array([]))] where r[k] == nil { r[k] = v }
        return JSONValue.object(r).any
    }

    private func text(_ k: String) -> String { raw[k]?.string ?? "" }
    var id: String { text("id") }
    var type: String { text("type") }
    var title: String { get { text("title") } set { raw["title"] = .string(newValue) } }
    var category: String { get { text("category") } set { raw["category"] = .string(newValue) } }
    var notes: String { get { text("notes") } set { raw["notes"] = .string(newValue) } }
    var project: String { get { text("project") } set { raw["project"] = newValue.isEmpty ? nil : .string(newValue) } }
    var favorite: Bool { get { raw["favorite"] == .bool(true) } set { raw["favorite"] = .bool(newValue) } }
    subscript(field: String) -> String {
        get { raw["fields"]?.object[field]?.string ?? "" }
        set { var f = raw["fields"]?.object ?? [:]; f[field] = .string(newValue); raw["fields"] = .object(f) }
    }
    var fieldValues: [String] { (raw["fields"]?.object ?? [:]).values.compactMap(\.string) }
    var files: [SafeFile] { get { (raw["files"]?.array ?? []).map(SafeFile.init) } set { raw["files"] = .array(newValue.map(\.json)) } }
    var extra: [SafeExtra] {
        get {
            (raw["extra"]?.array ?? []).map { let o = $0.object; return SafeExtra(label: o["label"]?.string ?? "", value: o["value"]?.string ?? "", secret: o["secret"] == .bool(true)) }
        }
        set { raw["extra"] = .array(newValue.map { .object(["label": .string($0.label), "value": .string($0.value), "secret": .bool($0.secret)]) }) }
    }

    var def: SafeType { SafeTypes.shared.type(type) }

    /// 列表里标题下面那行；号码和密钥打码
    var subtitle: String {
        guard let key = def.subtitle, !self[key].isEmpty else { return def.name }
        let kind = def.fields.first { $0.key == key }?.kind
        return kind == "code" || kind == "secret" ? Self.mask(self[key]) : self[key]
    }

    static func mask(_ v: String) -> String {
        let s = v.filter { !$0.isWhitespace }
        return s.count <= 4 ? "••••" : "•••• " + s.suffix(4)
    }

    /// 没填标题时按内容起一个，规则和桌面版一致
    var autoTitle: String {
        let main = ["bank", "company", "service", "product", "kind", "name", "holder", "ssid", "host", "url"].map { self[$0] }.first { !$0.isEmpty } ?? ""
        if type == "bankcard", !self["number"].isEmpty { return "\(self["bank"].isEmpty ? String(localized: "银行卡") : self["bank"]) \(Self.mask(self["number"]))" }
        if main.isEmpty { return def.name }
        return main == self["name"] ? "\(main) · \(def.name)" : main
    }

    enum Expiry { case expired, soon }
    /// 已过期，或 60 天内到期。到期日当天还算有效；只有月份的按当月最后一天
    var expiry: Expiry? {
        guard let key = def.expiry else { return nil }
        let p = self[key].split(separator: "-").compactMap { Int($0) }
        guard p.count == 2 || p.count == 3 else { return nil }
        let end = p.count == 3 ? DateComponents(year: p[0], month: p[1], day: p[2] + 1) : DateComponents(year: p[0], month: p[1] + 1, day: 1)
        guard let d = Calendar(identifier: .gregorian).date(from: end) else { return nil }
        return d <= .now ? .expired : d.timeIntervalSinceNow <= 60 * 86400 ? .soon : nil
    }

    /// 大模型 Key、接口 Key 可以整条复制成 .env 的格式
    var envText: String {
        func name(_ s: String) -> String { s.uppercased().replacing(/[^A-Z0-9]+/, with: "_").trimmingCharacters(in: CharacterSet(charactersIn: "_")) }
        func pick(_ a: String...) -> String { a.first { !$0.isEmpty } ?? "" }
        func line(_ k: String, _ v: String) -> String? {
            let v = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty { return nil }
            guard v.contains(where: { $0.isWhitespace || "#\"'".contains($0) }) else { return "\(k)=\(v)" }
            return "\(k)=\"\(v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n"))\""
        }
        switch type {
        case "llmkey":
            let p = ["Google Gemini": "GEMINI", "Hugging Face": "HF"][self["provider"]] ?? pick(name(self["provider"]), name(title), "LLM")
            return [line("\(p)_API_KEY", self["key"]), line("\(p)_BASE_URL", self["baseUrl"]), line("\(p)_MODEL", self["model"]), line("\(p)_ORG_ID", self["org"])].compactMap { $0 }.joined(separator: "\n")
        case "apikey":
            let p = pick(name(self["service"]), name(title), "API")
            let both = !self["key"].isEmpty && !self["secret"].isEmpty
            return [line("\(p)_APP_ID", self["appId"]), line(both ? "\(p)_KEY" : "\(p)_API_KEY", self["key"]), line(both ? "\(p)_SECRET" : "\(p)_API_KEY", self["secret"]), line("\(p)_ENDPOINT", self["endpoint"])].compactMap { $0 }.joined(separator: "\n")
        default: return ""
        }
    }
}

/// 条目类型，由 scripts/apple-templates.mjs 从桌面版的定义生成
struct SafeType: Decodable, Identifiable, Hashable {
    struct Field: Decodable, Hashable {
        let key: String
        let label: String
        let kind: String?
        let placeholder: String?
        var name: String { SafeTypes.word(label) }
        var hint: String { placeholder.map(SafeTypes.word) ?? "" }
    }
    let id: String
    let label: String
    let group: String
    let fields: [Field]
    /// 照片位的名字存在条目里，所以这里始终是中文原文，显示时再翻译
    let photos: [String]?
    let expiry: String?
    let subtitle: String?
    var name: String { SafeTypes.word(label) }

    var icon: String {
        switch id {
        case "idcard", "workpermit", "travel", "cert": "person.text.rectangle"
        case "passport", "visa": "globe"
        case "driver", "vehicle": "car"
        case "degree": "graduationcap"
        case "bankcard", "social": "creditcard"
        case "bankaccount": "building.columns"
        case "insurance": "umbrella"
        case "login": "key"
        case "apikey", "llmkey": "key.horizontal"
        case "server": "server.rack"
        case "wifi": "wifi"
        case "license": "checkmark.seal"
        case "bizlicense", "qualification": "building.2"
        case "invoice": "yensign.circle"
        case "contract": "signature"
        case "certfile", "keyfile", "profile": "lock.doc"
        case "project": "folder"
        case "note": "note.text"
        default: "doc"
        }
    }
}

struct SafeTypes: Decodable {
    struct Group: Decodable, Identifiable { let id: String; let label: String; var name: String { SafeTypes.word(label) } }
    /// 类型、字段、照片位的名字；译文来自桌面版的词表
    static func word(_ s: String) -> String { Bundle.main.localizedString(forKey: s, value: s, table: "SafeTypes") }
    let groups: [Group]
    let types: [SafeType]
    static let shared: SafeTypes = {
        let url = Bundle.main.url(forResource: "safe-types", withExtension: "json")!
        return try! JSONDecoder().decode(SafeTypes.self, from: Data(contentsOf: url))
    }()
    func type(_ id: String) -> SafeType { types.first { $0.id == id } ?? types.last! }
}

// MARK: 证件夹

@MainActor
@Observable
final class Safe {
    private struct Status: Decodable { let exists: Bool; let unlocked: Bool; let hint: String }
    enum Phase { case loading, setup, locked, open }

    private(set) var phase = Phase.loading
    private(set) var hint = ""
    private(set) var items: [SafeItem] = []
    var problem: String?
    /// 上过几次锁
    @ObservationIgnored private var locks = 0

    /// 项目本身也是一种条目，单独列
    var entries: [SafeItem] { items.filter { $0.type != "project" } }
    var projects: [SafeItem] { items.filter { $0.type == "project" }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
    func item(_ id: String?) -> SafeItem? { items.first { $0.id == id } }

    /// 打开证件夹、或者笔记库有变化时调用
    func refresh() async {
        let round = locks
        do {
            let s: Status = try await Core.call("safe_status")
            let list: [SafeItem] = s.unlocked ? try await Core.call("safe_list") : []
            // 读的这会儿上了锁：读到的东西作废，不能把解密后的条目又放回内存
            guard round == locks else { return }
            hint = s.hint
            items = list
            phase = !s.exists ? .setup : s.unlocked ? .open : .locked
        } catch { if round == locks { problem = error.localizedDescription } }
    }

    /// 返回恢复密钥，只有这一次能看到
    func setup(_ password: String, hint: String) async throws -> String { try await Core.call("safe_setup", ["password": password, "hint": hint]) }

    func unlock(_ password: String) async throws {
        try await Core.run("safe_unlock", ["password": password])
        await refresh()
    }

    func recover(_ key: String, newPassword: String) async throws {
        try await Core.run("safe_recover", ["recovery": key, "password": newPassword, "hint": ""])
        await refresh()
    }

    func lock() async {
        guard phase == .open else { return }
        locks += 1
        items = []
        phase = .locked
        try? await Core.run("safe_lock")
    }

    @discardableResult
    func save(_ item: SafeItem) async throws -> SafeItem {
        let saved: SafeItem = try await Core.call("safe_save", ["item": item.any])
        items.removeAll { $0.id == saved.id }
        items.insert(saved, at: 0)
        return saved
    }

    func delete(_ item: SafeItem) async {
        do {
            try await Core.run("safe_delete", ["id": item.id, "files": item.files.map(\.id)])
            items.removeAll { $0.id == item.id }
        } catch { problem = error.localizedDescription }
    }

    func attach(_ data: Data, name: String, mime: String, slot: String?) async throws -> SafeFile {
        SafeFile(id: try await Core.safeAttach(data), name: name, mime: mime, size: data.count, slot: slot)
    }
    func removeFiles(_ ids: [String]) async { for id in ids { try? await Core.run("safe_remove_file", ["id": id]) } }

    // MARK: 指纹 / 面容解锁。数据密钥存在系统钥匙串里，读取时由系统验证，只在这台设备上有效

    private static let keychain: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "com.qxsclass.cloudnotebook.safe", kSecAttrAccount: "dek", kSecUseDataProtectionKeychain: true,
    ]
    private(set) var biometric = UserDefaults.standard.bool(forKey: "safe.biometric")
    static let biometryName: String? = {
        let c = LAContext()
        guard c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        return switch c.biometryType { case .faceID: String(localized: "面容 ID"); case .touchID: String(localized: "触控 ID"); default: nil }
    }()

    private func setBiometric(_ on: Bool) {
        biometric = on
        UserDefaults.standard.set(on, forKey: "safe.biometric")
    }

    func enableBiometric() async {
        do {
            let key: String = try await Core.call("safe_export_key")
            // 录入了新的指纹或面容，这一条就自动作废，要重新用主密码解锁
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil) else { throw CoreError("这台设备不支持") }
            SecItemDelete(Self.keychain as CFDictionary)
            var q = Self.keychain
            q[kSecAttrAccessControl] = access
            q[kSecValueData] = Data(key.utf8)
            let s = SecItemAdd(q as CFDictionary, nil)
            guard s == errSecSuccess else { throw CoreError(String(localized: "没能存进钥匙串（\(Int(s))）")) }
            setBiometric(true)
        } catch { problem = error.localizedDescription }
    }

    func disableBiometric() {
        SecItemDelete(Self.keychain as CFDictionary)
        setBiometric(false)
    }

    func unlockWithBiometric() async {
        let context = LAContext()
        context.localizedReason = String(localized: "解锁证件夹")
        var q = Self.keychain
        q[kSecReturnData] = true
        q[kSecUseAuthenticationContext] = context
        let (status, data) = await Task.detached { () -> (OSStatus, Data?) in
            var out: CFTypeRef?
            let s = SecItemCopyMatching(q as CFDictionary, &out)
            return (s, out as? Data)
        }.value
        switch status {
        case errSecSuccess:
            do {
                try await Core.run("safe_unlock_with_key", ["key": String(decoding: data ?? Data(), as: UTF8.self)])
                await refresh()
            } catch { disableBiometric(); problem = error.localizedDescription }
        case errSecUserCanceled, errSecAuthFailed: break
        case errSecItemNotFound:
            setBiometric(false)
            problem = String(localized: "指纹或面容有变动，请用主密码解锁后重新开启快速解锁")
        default: problem = String(localized: "快速解锁失败（\(Int(status))）")
        }
    }
}

// MARK: 两步验证码（TOTP, RFC 6238）

enum TOTP {
    /// 也接受 otpauth://totp/...?secret=XXX 形式的链接
    static func code(_ raw: String, at date: Date = .now) -> (code: String, remaining: Int)? {
        let secret = raw.firstMatch(of: /(?i)[?&]secret=([^&]+)/).map { String($0.1).removingPercentEncoding ?? String($0.1) } ?? raw
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var key = Data()
        var (bits, value) = (0, 0)
        for c in secret.uppercased() {
            guard let i = alphabet.firstIndex(of: c) else { continue }
            value = (value << 5 | i) & 0xFFFF
            bits += 5
            if bits >= 8 { bits -= 8; key.append(UInt8(value >> bits & 255)) }
        }
        guard key.count >= 10 else { return nil }
        let t = Int(date.timeIntervalSince1970)
        let counter = withUnsafeBytes(of: UInt64(t / 30).bigEndian) { Data($0) }
        let h = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: SymmetricKey(data: key)))
        let o = Int(h[19] & 15)
        let n = (Int(h[o] & 127) << 24 | Int(h[o + 1]) << 16 | Int(h[o + 2]) << 8 | Int(h[o + 3])) % 1_000_000
        return (String(format: "%06d", n), 30 - t % 30)
    }
}

// MARK: 剪贴板

enum Clipboard {
    /// 敏感内容 30 秒后自动清掉，也不同步到其它设备的剪贴板
    static func copy(_ text: String, secret: Bool) {
        #if os(iOS)
        if secret {
            UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(30)])
        } else { UIPasteboard.general.string = text }
        #else
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        guard secret else { return }
        // 剪贴板历史类的工具看到这个标记就不会记下来
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let count = pb.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            if pb.changeCount == count { pb.clearContents() }
        }
        #endif
    }
}

func randomPassword(_ length: Int = 20) -> String {
    // 去掉了容易看混的字符
    let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789!@#$%^&*-_=+")
    var g = SystemRandomNumberGenerator()
    return String((0..<length).map { _ in chars.randomElement(using: &g)! })
}
