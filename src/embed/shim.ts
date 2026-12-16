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

const toBase64 = (bytes: Uint8Array) => {
  let s = ''
  // 一次塞太多参数会爆栈，分段拼
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(s)
}

export function invoke<T>(cmd: string, args?: unknown, options?: { headers?: Record<string, string> }): Promise<T> {
  // 语言由外壳决定，不用告诉原生
  if (cmd === 'set_language') return Promise.resolve(undefined as T)
  const b = bridge()
  if (!b) return Promise.reject(new Error(`no native bridge for ${cmd}`))
  return new Promise<T>((resolve, reject) => {
    const id = ++seq
    pending.set(id, { resolve: resolve as (v: unknown) => void, reject })
    // 图片的字节没法直接递给原生，转成 base64；笔记路径和扩展名在请求头里
    const body = args instanceof Uint8Array ? { base64: toBase64(args), ...options?.headers } : (args ?? {})
    b.postMessage({ kind: 'invoke', id, cmd, args: body })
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

/** 存文件由原生一侧做，网页里不弹保存框 */
export async function save() {
  return null
}

/** 窗口归原生外壳管：网页里对窗口的操作（设主题、拖动、显示）都不用做 */
export function getCurrentWindow() {
  return { setTheme: async () => {}, startDragging: async () => {}, toggleMaximize: async () => {}, show: async () => {} }
}

export async function popupMenu() {}

export function getCurrentWebview() {
  return { onDragDropEvent: async () => () => {} }
}
