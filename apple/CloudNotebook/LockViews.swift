import SwiftUI

/// 解锁之后接着要做的事
struct LockRequest: Identifiable {
    let id = UUID()
    let then: @MainActor () async -> Void
}

/// 输密码。笔记库还没设过密码时先设一个，并给出恢复密钥
struct PasswordForm: View {
    @Environment(Library.self) private var library
    let done: @MainActor () async -> Void
    @State private var password = ""
    @State private var again = ""
    @State private var hint = ""
    @State private var message = ""
    @State private var busy = false
    @State private var recovery: String?

    var body: some View {
        Form {
            if let recovery {
                Section {
                    Text(recovery).font(.body.monospaced()).textSelection(.enabled)
                    Button("我已经抄下来了") { Task { await done() } }
                } header: { Text("恢复密钥") } footer: {
                    Text("忘记密码时只有它能找回加密笔记。它只显示这一次，请抄下来放在安全的地方。")
                }
            } else {
                Section {
                    SecureField("密码", text: $password).onSubmit(submit)
                    if !library.hasPassword {
                        SecureField("再输一次", text: $again)
                        TextField("密码提示（可不填）", text: $hint)
                    }
                    Button(action: submit) { if busy { ProgressView() } else { Text(library.hasPassword ? "解锁" : "设置密码") } }
                        .disabled(busy || password.isEmpty)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if !message.isEmpty { Text(message).foregroundStyle(.red) }
                        if library.hasPassword {
                            if let h = library.passwordHint { Text("提示：\(h)") }
                        } else {
                            Text("至少 8 位。Mac 和 iPhone 用同一个密码。")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func submit() {
        guard !busy else { return }
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                if library.hasPassword {
                    if try await library.unlock(password) { await done() } else { message = String(localized: "密码不对") }
                } else if password != again {
                    message = String(localized: "两次输入的密码不一样")
                } else {
                    recovery = try await library.setPassword(password, hint: hint)
                }
            } catch { message = error.localizedDescription }
        }
    }
}

struct PasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: LockRequest

    var body: some View {
        NavigationStack {
            PasswordForm { dismiss(); await request.then() }
                .navigationTitle("加密笔记")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 420, height: 320)
        #endif
        .presentationDetents([.medium, .large])
    }
}
