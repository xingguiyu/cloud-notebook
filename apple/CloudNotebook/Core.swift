import Foundation

struct CoreError: LocalizedError {
    let errorDescription: String?
    /// 核心给的错误是中文原文，在词表里有译文就换成当前语言
    init(_ message: String) { errorDescription = Bundle.main.localizedString(forKey: message, value: message, table: nil) }
}

/// 调用共用的 Rust 核心。都在后台队列上跑：核心会读写磁盘，iCloud 上的文件还可能要等下载。
enum Core {
    /// 会改动文件的操作排成一队，先点的先做：连着两次保存不能后到先得
    private static let writes = DispatchQueue(label: "core.writes", qos: .userInitiated)
    private static let reads = DispatchQueue(label: "core.reads", qos: .userInitiated, attributes: .concurrent)
    private static let readOnly: Set<String> = ["snapshot", "tree", "read", "read_many", "find", "trash_list", "history_list", "history_read", "lock_status", "download", "safe_status"]

    private struct Answer<T: Decodable>: Decodable {
        let ok: T?
        let err: String?
    }
    struct Nothing: Decodable { init(from decoder: Decoder) throws {} }

    /// 取核心的结果；结果可能是空（比如还没有缓存）时用这个
    static func optional<T: Decodable>(_ method: String, _ args: [String: Any] = [:]) async throws -> T? {
        let json = try JSONSerialization.data(withJSONObject: args)
        let queue = readOnly.contains(method) ? reads : writes
        return try await withCheckedThrowingContinuation { done in
            queue.async {
                done.resume(with: Result { try decode(cn_call(method, String(decoding: json, as: UTF8.self))) })
            }
        }
    }

    static func call<T: Decodable>(_ method: String, _ args: [String: Any] = [:]) async throws -> T {
        guard let value: T = try await optional(method, args) else { throw CoreError("\(method) 没有返回结果") }
        return value
    }

    static func run(_ method: String, _ args: [String: Any] = [:]) async throws {
        let _: Nothing? = try await optional(method, args)
    }

    /// 把图片存到笔记旁边，返回写进 Markdown 的相对路径
    static func saveImage(note: String, ext: String, data: Data) async throws -> String {
        try await withCheckedThrowingContinuation { done in
            writes.async {
                done.resume(with: Result {
                    let p = data.withUnsafeBytes { cn_save_image(note, ext, $0.bindMemory(to: UInt8.self).baseAddress, data.count) }
                    guard let rel: String = try decode(p) else { throw CoreError("图片没存下来") }
                    return rel
                })
            }
        }
    }

    /// 加密保存证件夹的附件，返回附件 id
    static func safeAttach(_ data: Data) async throws -> String {
        try await withCheckedThrowingContinuation { done in
            writes.async {
                done.resume(with: Result {
                    guard let id: String = try decode(data.withUnsafeBytes({ cn_safe_attach($0.bindMemory(to: UInt8.self).baseAddress, data.count) })) else { throw CoreError("附件没存下来") }
                    return id
                })
            }
        }
    }

    /// 解密证件夹的附件
    static func safeFile(_ id: String) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            reads.async {
                done.resume(with: Result {
                    var n = 0
                    guard let p = cn_safe_file(id, &n) else { throw CoreError("附件还没同步过来，或已被删除") }
                    defer { cn_free_bytes(p, n) }
                    return Data(bytes: p, count: n)
                })
            }
        }
    }

    private static func decode<T: Decodable>(_ p: UnsafeMutablePointer<CChar>?) throws -> T? {
        guard let p else { throw CoreError("核心没有回应") }
        defer { cn_free(p) }
        let answer = try JSONDecoder().decode(Answer<T>.self, from: Data(bytes: p, count: strlen(p)))
        if let err = answer.err { throw CoreError(err) }
        return answer.ok
    }
}
