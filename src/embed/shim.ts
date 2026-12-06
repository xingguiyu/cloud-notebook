/**
 * 原生外壳（SwiftUI）里嵌入编辑器时，代替 Tauri 的那几个模块。
 * 编辑器的代码不改：构建时把 `@tauri-apps/*` 指到这个文件，调用就变成发给原生一侧的消息。
 */
type Reply = { resolve: (v: unknown) => void; reject: (e: unknown) => void }
const pending = new Map<number, Reply>()
let seq = 0

interface Bridge { postMessage(message: unknown): void }
const bridge = (): Bridge | undefined => (window as unknown as { webkit?: { messageHandlers?: { cn?: Bridge } } }).webkit?.messageHandlers?.cn

/** 给原生一侧发一条不需要回答的消息 */
export function post(kind: string, payload: Record<string, unknown> = {}) {
  bridge()?.postMessage({ kind, ...payload })
}

/** 原生一侧答复一次调用：`window.__cnReply(id, ok, value)` */
;(window as unknown as Record<string, unknown>).__cnReply = (id: number, ok: boolean, value: unknown) => {
  const p = pending.get(id)
  if (!p) return
  pending.delete(id)
  ok ? p.resolve(value) : p.reject(value)
}

export function invoke<T>(cmd: string, args?: unknown): Promise<T> {
  // 语言由外壳决定，不用告诉原生
  if (cmd === 'set_language') return Promise.resolve(undefined as T)
  const b = bridge()
  if (!b) return Promise.reject(new Error(`no native bridge for ${cmd}`))
  return new Promise<T>((resolve, reject) => {
    const id = ++seq
    pending.set(id, { resolve: resolve as (v: unknown) => void, reject })
    b.postMessage({ kind: 'invoke', id, cmd, args: args ?? {} })
  })
}

/** 笔记库里的文件（图片）通过原生一侧注册的 vault:// 协议读 */
export function convertFileSrc(path: string, protocol = 'asset') {
  return `${protocol}://localhost/${encodeURIComponent(path)}`
}

export async function listen(_event: string, _handler: (e: { payload: unknown }) => void) {
  return () => {}
}

export async function openUrl(url: string) {
  post('open-url', { url })
}

export function getCurrentWebview() {
  return { onDragDropEvent: async () => () => {} }
}
