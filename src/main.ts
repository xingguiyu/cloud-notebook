import { invoke } from '@tauri-apps/api/core'
import { createApp } from 'vue'
import { isMobile, screen } from './platform'
import './native/native.css'
import './native/glass.css'
import { installNativeBehavior } from './native/native'
import './prefs'
import App from './App.vue'
import { lang, t } from './i18n'

installNativeBehavior()

// 运行时错误转发到终端，白屏时能看到原因
const report = (msg: string) => invoke('js_error', { message: msg }).catch(() => {})
window.addEventListener('error', (e) => report(`${e.message} @ ${e.filename}:${e.lineno}`))
window.addEventListener('unhandledrejection', (e) => report(`未处理的 Promise 异常：${e.reason?.stack ?? e.reason}`))

const app = createApp(App)
app.config.globalProperties.$t = t
document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en'
app.config.errorHandler = (err, _vm, info) => report(`Vue ${info}: ${(err as Error)?.stack ?? err}`)
app.mount('#app')

if (isMobile) {
  document.documentElement.classList.add('touch')
  // 键盘弹出时网页本身不会变矮，底部的内容（格式工具栏、正在输入的那一行）会被键盘盖住。
  // 把界面的高度跟到「看得见的那一块」上，并且不让系统为了露出光标而把整页往上推。
  // 向系统问屏幕的几何信息，写成 CSS 变量（见 native.css 里的 --sa-*）。转屏、开合折叠屏、从后台回来都会变，变了再问。
  // 系统在转屏动画结束后才给出新值，所以隔一会儿再问一次。
  interface Geometry { size: [number, number]; insets: [number, number, number, number]; bar_edge: number; occlusions: number[][]; divisions: number[][] }
  let lastLogged = ''
  const askGeometry = () =>
    invoke<Geometry>('screen_geometry')
      .then((g) => {
        const root = document.documentElement
        const [top, right, bottom, left] = g.insets
        root.style.setProperty('--n-top', `${top}px`)
        root.style.setProperty('--n-right', `${right}px`)
        root.style.setProperty('--n-bottom', `${bottom}px`)
        root.style.setProperty('--n-left', `${left}px`)
        const w = g.size[0] || window.innerWidth
        const h = g.size[1] || window.innerHeight
        // 竖向状态栏：系统说放在哪一边（界面从左到右排，行尾就是右边），并且那一边确实有东西挡着，
        // 或者没报挡住的区域但屏幕是横着的宽屏（折叠屏展开横拿）
        const side = g.bar_edge === 2 ? 'right' : g.bar_edge === 1 ? 'left' : ''
        const onSide = g.occlusions.filter(([x, y, rw, rh]) => rh < h * 0.8 && y < h / 2 && (side === 'right' ? x + rw / 2 > w * 0.75 : x + rw / 2 < w * 0.25))
        const rail = side && (onSide.length || (w > h && w >= 800)) ? (side as 'left' | 'right') : ''
        screen.rail = rail
        root.classList.toggle('rail-right', rail === 'right')
        root.classList.toggle('rail-left', rail === 'left')
        if (rail) {
          // 竖栏的宽度：系统给的那一边的安全区；没给就按被挡住的区域算，再不行用 84
          const inset = rail === 'right' ? right : left
          const fromRegion = Math.max(0, ...onSide.map(([x, , rw]) => (rail === 'right' ? w - x : x + rw)))
          const width = Math.max(inset, fromRegion, inset || fromRegion ? 0 : 84)
          // 系统的状态栏占到哪儿为止：我们的按钮从它下面开始排
          const below = onSide.length ? Math.max(...onSide.map(([, y, , rh]) => y + rh)) + 14 : 178
          root.style.setProperty('--rail-w', `${Math.round(width)}px`)
          root.style.setProperty('--rail-top', `${Math.round(below)}px`)
        }
        const line = `${Math.round(w)}x${Math.round(h)} web=${window.innerWidth}x${window.innerHeight} insets=${g.insets.map(Math.round)} edge=${g.bar_edge} occl=${JSON.stringify(g.occlusions.map((r) => r.map(Math.round)))} div=${JSON.stringify(g.divisions.map((r) => r.map(Math.round)))} rail=${rail}`
        if (line !== lastLogged) {
          lastLogged = line
          invoke('debug_log', { line: `${new Date().toISOString().slice(11, 19)} ${line}` }).catch(() => {})
        }
      })
      .catch((e) => invoke('debug_log', { line: `screen_geometry failed: ${e}` }).catch(() => {}))
  const refreshInsets = () => [0, 350, 1000].forEach((ms) => window.setTimeout(askGeometry, ms))
  refreshInsets()
  window.addEventListener('resize', refreshInsets)
  window.addEventListener('orientationchange', refreshInsets)
  document.addEventListener('visibilitychange', () => document.visibilityState === 'visible' && refreshInsets())
  const vv = window.visualViewport
  if (vv) {
    const fit = () => {
      document.documentElement.style.setProperty('--vvh', `${Math.round(vv.height)}px`)
      document.documentElement.classList.toggle('kb', window.innerHeight - vv.height > 120)
      if (window.scrollY || vv.offsetTop) window.scrollTo(0, 0)
    }
    vv.addEventListener('resize', fit)
    vv.addEventListener('scroll', fit)
    fit()
  }
}
